import XCTest
@testable import OpenCircuitKit

/// Decision 114c: a time-zone change re-keys the daily step rollups. Every fixture is synthetic and
/// rounded, wholly in the past. The two fixed-offset zones have no DST, so a December date is UTC-6
/// and UTC-5 exactly; the DST zone is used only where a DST change is the point of the test.
final class DayKeyReconcileTests: XCTestCase {

    private let west = DayKeyReconcileTests.calendar("America/Regina")    // UTC-6 all year
    private let east = DayKeyReconcileTests.calendar("America/Bogota")    // UTC-5 all year
    private let eastTwin = DayKeyReconcileTests.calendar("America/Lima")  // UTC-5 all year
    private let dst = DayKeyReconcileTests.calendar("America/New_York")
    private let retention = 30

    private static func calendar(_ id: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: id)!
        return c
    }

    private func at(_ cal: Calendar, _ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    /// One strap-shaped minute.
    private func minute(_ start: Date, _ delta: Int) -> DayKeyReconcile.Sample {
        DayKeyReconcile.Sample(start: start, end: start.addingTimeInterval(60), delta: delta)
    }

    /// The rows the producers write: each sample summed under the start of ITS ingest calendar's day,
    /// as `startOfDay` at ingest time does on master.
    private func rowsAsIngested(_ parts: [(DayKeyReconcile.Sample, Calendar)],
                                updatedAt: Date) -> [DayKeyReconcile.Row] {
        var byDay: [Date: Int] = [:]
        for (s, cal) in parts { byDay[cal.startOfDay(for: s.lastInstant), default: 0] += s.delta }
        return byDay.map { DayKeyReconcile.Row(day: $0.key, steps: $0.value, updatedAt: updatedAt) }
            .sorted { $0.day < $1.day }
    }

    private func total(_ rows: [DayKeyReconcile.Row]) -> Int { rows.reduce(0) { $0 + $1.steps } }

    private func steps(on day: Date, _ rows: [DayKeyReconcile.Row]) -> Int? {
        rows.first { $0.day == day }?.steps
    }

    private func assertInvariant(_ plan: DayKeyReconcile.Plan, before: [DayKeyReconcile.Row],
                                 calendar: Calendar, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(total(plan.rows), total(before), "grand total conserved", file: file, line: line)
        let keys = plan.rows.map(\.day)
        XCTAssertEqual(Set(keys).count, keys.count, "one row per key", file: file, line: line)
        let dates = keys.map { calendar.dateComponents([.year, .month, .day], from: $0) }
        XCTAssertEqual(Set(dates).count, dates.count, "one row per local date", file: file, line: line)
        for k in keys { XCTAssertEqual(calendar.startOfDay(for: k), k, "every key a local midnight", file: file, line: line) }
    }

    // MARK: The reported shape and its relatives

    func testWestToEastSplitBecomesOneRowWithTodaysSampleTotal() {
        let morning = minute(at(west, 2025, 12, 10, 9), 7_200)
        let yesterday = minute(at(west, 2025, 12, 9, 12), 800)
        // 23:30 in the old zone is 00:30 in the new one: between the two midnights.
        let between = minute(at(west, 2025, 12, 9, 23, 30), 200)
        let evening = minute(at(east, 2025, 12, 10, 18), 1_200)
        let now = at(east, 2025, 12, 10, 20)
        let before = rowsAsIngested([(yesterday, west), (between, west), (morning, west), (evening, east)],
                                    updatedAt: now)
        // Master's shape: two rows name the 10th, and the exact-key read sees only the later part.
        XCTAssertEqual(before.count, 3)
        XCTAssertEqual(steps(on: east.startOfDay(for: now), before), 1_200)

        let plan = DayKeyReconcile.plan(rows: before, samples: [yesterday, between, morning, evening],
                                        now: now, retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertFalse(plan.fallback)
        XCTAssertTrue(plan.changed)
        // Today = every sample whose last instant falls in today's span in the zone in force now.
        XCTAssertEqual(steps(on: east.startOfDay(for: now), plan.rows), 8_600)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 9), plan.rows), 800)
        XCTAssertEqual(plan.rows.count, 2)
    }

    func testEastToWestSplitHandsThePreviousDayTheMinutesBetweenMidnights() {
        let yesterday = minute(at(east, 2025, 12, 9, 12), 800)
        // 00:30 in the old zone is 23:30 the day before in the new one.
        let between = minute(at(east, 2025, 12, 10, 0, 30), 200)
        let morning = minute(at(east, 2025, 12, 10, 9), 7_200)
        let evening = minute(at(west, 2025, 12, 10, 18), 1_200)
        let now = at(west, 2025, 12, 10, 20)
        let before = rowsAsIngested([(yesterday, east), (between, east), (morning, east), (evening, west)],
                                    updatedAt: now)
        XCTAssertEqual(before.count, 3)

        let plan = DayKeyReconcile.plan(rows: before, samples: [yesterday, between, morning, evening],
                                        now: now, retentionDays: retention, calendar: west)
        assertInvariant(plan, before: before, calendar: west)
        XCTAssertFalse(plan.fallback)
        XCTAssertEqual(steps(on: west.startOfDay(for: now), plan.rows), 8_400)
        XCTAssertEqual(steps(on: at(west, 2025, 12, 9), plan.rows), 1_000)
    }

    func testAZoneChangeAcrossMidnightAttributesEachMinuteToItsCurrentZoneDay() {
        // East to west a little after midnight: the clock goes back into "yesterday".
        let earlier = minute(at(east, 2025, 12, 9, 15), 800)
        let afterMidnightEast = minute(at(east, 2025, 12, 10, 0, 10), 100)   // 23:10 on the 9th, west
        let lateWest = minute(at(west, 2025, 12, 9, 23, 45), 100)
        let nextMorning = minute(at(west, 2025, 12, 10, 8), 7_200)
        let now = at(west, 2025, 12, 10, 12)
        let before = rowsAsIngested([(earlier, east), (afterMidnightEast, east), (lateWest, west),
                                     (nextMorning, west)], updatedAt: now)
        XCTAssertEqual(before.count, 4)   // the 9th and the 10th, each twice

        let plan = DayKeyReconcile.plan(rows: before, samples: [earlier, afterMidnightEast, lateWest, nextMorning],
                                        now: now, retentionDays: retention, calendar: west)
        assertInvariant(plan, before: before, calendar: west)
        // Nearest midnight would leave the 00:10 minute on the 10th; the samples put it on the 9th.
        XCTAssertEqual(steps(on: at(west, 2025, 12, 9), plan.rows), 1_000)
        XCTAssertEqual(steps(on: at(west, 2025, 12, 10), plan.rows), 7_200)
    }

    func testAttributionIsByLastInstantNotByStart() {
        // A ring-shaped reading: starts before the current zone's midnight, arrives after it.
        let ring = DayKeyReconcile.Sample(start: at(east, 2025, 12, 9, 23, 50), end: at(east, 2025, 12, 10, 0, 5),
                                          delta: 1_200)
        // A reading that ends exactly at midnight belongs to the day before (its last second).
        let atMidnight = DayKeyReconcile.Sample(start: at(east, 2025, 12, 9, 23, 55), end: at(east, 2025, 12, 10),
                                                delta: 800)
        XCTAssertEqual(ring.lastInstant, at(east, 2025, 12, 10, 0, 5).addingTimeInterval(-1))
        XCTAssertEqual(atMidnight.lastInstant, at(east, 2025, 12, 9, 23, 59).addingTimeInterval(59))
        let now = at(east, 2025, 12, 10, 12)
        // Stored under the old zone: both on the 9th's row there.
        let before = [DayKeyReconcile.Row(day: at(west, 2025, 12, 9), steps: 2_000, updatedAt: now)]
        let plan = DayKeyReconcile.plan(rows: before, samples: [ring, atMidnight], now: now,
                                        retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 10), plan.rows), 1_200)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 9), plan.rows), 800)
    }

    // MARK: A full window keyed in the old zone (114j(2))

    /// Decision 114j(2): a phone holding a whole retention window of rows keyed in the old zone, with
    /// steps in the hour between the two midnights every day, then the zone change. The first window
    /// date is move-only, so neither the edge hour nor samples already pruned there can fail the
    /// coverage check: the rest of the window is recomputed, and today is exactly its samples.
    func testAFullOldZoneWindowWithStepsInTheEdgeHourIsRecomputed() {
        // West to east, the reported shape; east to west at a time of day when the edge hour of the
        // first window date has already been pruned.
        let cases: [(old: Calendar, new: Calendar, now: Date, edgeHour: Int, edgeMinute: Int)] = [
            (west, east, at(east, 2025, 12, 10, 20), 23, 30),
            (east, west, at(west, 2025, 12, 10, 23, 30), 0, 15),
        ]
        for c in cases {
            var parts: [(DayKeyReconcile.Sample, Calendar)] = []
            for back in 0...40 {
                let day = c.old.date(byAdding: .day, value: -back, to: c.old.startOfDay(for: c.now))!
                let morning = minute(day.addingTimeInterval(9 * 3_600), 800)
                let edge = minute(day.addingTimeInterval(Double(c.edgeHour * 3_600 + c.edgeMinute * 60)), 200)
                for s in [morning, edge] where s.end <= c.now.addingTimeInterval(-3_600 * 4) { parts.append((s, c.old)) }
            }
            // After the change, in the new zone: today's evening.
            parts.append((minute(c.now.addingTimeInterval(-3_600), 1_200), c.new))
            let before = rowsAsIngested(parts, updatedAt: c.now)
            // What `pruneExpiredSamples` leaves: nothing that starts before now - 30 days.
            let cutoff = c.new.date(byAdding: .day, value: -retention, to: c.now)!
            let samples = parts.map(\.0).filter { $0.start >= cutoff }

            let plan = DayKeyReconcile.plan(rows: before, samples: samples, now: c.now,
                                            retentionDays: retention, calendar: c.new)
            let label = c.new.timeZone.identifier
            assertInvariant(plan, before: before, calendar: c.new)
            XCTAssertFalse(plan.fallback, label)
            let today = c.new.startOfDay(for: c.now)
            let tomorrow = DayRollover.nextDayStart(after: c.now, calendar: c.new)
            let truth = samples.filter { $0.lastInstant >= today && $0.lastInstant < tomorrow }.reduce(0) { $0 + $1.delta }
            XCTAssertEqual(steps(on: today, plan.rows), truth, label)
            // Every recomputed date after the window's first two is exactly its samples by last instant.
            let firstRecomputed = DayRollover.nextDayStart(
                after: DayKeyReconcile.windowStart(now: c.now, retentionDays: retention, calendar: c.new), calendar: c.new)
            var day = DayRollover.nextDayStart(after: firstRecomputed, calendar: c.new)
            while day <= today {
                let next = DayRollover.nextDayStart(after: day, calendar: c.new)
                let expected = samples.filter { $0.lastInstant >= day && $0.lastInstant < next }.reduce(0) { $0 + $1.delta }
                XCTAssertEqual(steps(on: day, plan.rows) ?? 0, expected, "\(label) \(day)")
                day = next
            }
        }
    }

    // MARK: Nothing to do

    func testTwoZonesWithEqualOffsetsMoveNothing() {
        let samples = [minute(at(east, 2025, 12, 9, 10), 800), minute(at(east, 2025, 12, 10, 10), 7_200)]
        let now = at(east, 2025, 12, 10, 20)
        let before = rowsAsIngested(samples.map { ($0, east) }, updatedAt: now)
        let plan = DayKeyReconcile.plan(rows: before, samples: samples, now: now,
                                        retentionDays: retention, calendar: eastTwin)
        XCTAssertFalse(plan.changed)
        XCTAssertEqual(plan.rows, before)
        XCTAssertNil(DayKeyReconcile.breadcrumb(plan))
    }

    func testADSTChangeInsideOneZoneRewritesNothing() {
        // Fall back (a 25-hour day) and spring forward (a 23-hour day), rows written in the same zone.
        let samples = [minute(at(dst, 2025, 11, 1, 22), 800), minute(at(dst, 2025, 11, 2, 1, 30), 100),
                       minute(at(dst, 2025, 11, 2, 23, 30), 1_200), minute(at(dst, 2025, 11, 3, 6), 7_200)]
        let now = at(dst, 2025, 11, 3, 12)
        let before = rowsAsIngested(samples.map { ($0, dst) }, updatedAt: now)
        let plan = DayKeyReconcile.plan(rows: before, samples: samples, now: now,
                                        retentionDays: retention, calendar: dst)
        XCTAssertFalse(plan.changed)
        XCTAssertEqual(plan.rows, before)

        let spring = [minute(at(dst, 2025, 3, 8, 23, 30), 800), minute(at(dst, 2025, 3, 9, 3, 30), 1_200),
                      minute(at(dst, 2025, 3, 9, 23, 30), 7_200)]
        let springNow = at(dst, 2025, 3, 10, 9)
        let springRows = rowsAsIngested(spring.map { ($0, dst) }, updatedAt: springNow)
        let springPlan = DayKeyReconcile.plan(rows: springRows, samples: spring, now: springNow,
                                              retentionDays: retention, calendar: dst)
        XCTAssertFalse(springPlan.changed)
        // Rows older than the window (no samples) in the same zone don't move either.
        let oldRows = [DayKeyReconcile.Row(day: at(dst, 2025, 3, 9), steps: 800, updatedAt: springNow),
                       DayKeyReconcile.Row(day: at(dst, 2025, 11, 2), steps: 1_200, updatedAt: springNow)]
        let oldPlan = DayKeyReconcile.plan(rows: oldRows, samples: [], now: at(dst, 2026, 2, 1),
                                           retentionDays: retention, calendar: dst)
        XCTAssertFalse(oldPlan.changed)
    }

    func testASecondPlanOverItsOwnResultChangesNothing() {
        let samples = [minute(at(west, 2025, 12, 9, 23, 30), 200), minute(at(west, 2025, 12, 10, 9), 7_200),
                       minute(at(east, 2025, 12, 10, 18), 1_200)]
        let now = at(east, 2025, 12, 10, 20)
        let before = rowsAsIngested([(samples[0], west), (samples[1], west), (samples[2], east)], updatedAt: now)
        let first = DayKeyReconcile.plan(rows: before, samples: samples, now: now,
                                         retentionDays: retention, calendar: east)
        XCTAssertTrue(first.changed)
        let second = DayKeyReconcile.plan(rows: first.rows, samples: samples, now: now,
                                          retentionDays: retention, calendar: east)
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.rows, first.rows)

        // The same for the move-only fallback.
        let fallback = DayKeyReconcile.plan(rows: before, samples: [], now: now,
                                            retentionDays: retention, calendar: east)
        XCTAssertTrue(fallback.fallback)
        let again = DayKeyReconcile.plan(rows: fallback.rows, samples: [], now: now,
                                         retentionDays: retention, calendar: east)
        XCTAssertFalse(again.changed)
    }

    // MARK: When the samples can't account for the rows

    func testRowsWithNoSamplesInsideTheWindowAreMovedNotRecomputed() {
        // A wipe-restore re-inserts rollups and no samples: split rows, recent, nothing to recompute from.
        let now = at(east, 2025, 12, 10, 20)
        let before = [DayKeyReconcile.Row(day: at(west, 2025, 12, 9), steps: 1_000, updatedAt: now.addingTimeInterval(-90_000)),
                      DayKeyReconcile.Row(day: at(west, 2025, 12, 10), steps: 7_200, updatedAt: now.addingTimeInterval(-3_600),
                                          healthWrittenSteps: 800),
                      DayKeyReconcile.Row(day: at(east, 2025, 12, 10), steps: 1_200, updatedAt: now,
                                          healthWrittenSteps: 400)]
        let plan = DayKeyReconcile.plan(rows: before, samples: [], now: now, retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertTrue(plan.fallback)
        XCTAssertEqual(plan.recomputedDays, 0)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 10), plan.rows), 8_400)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 9), plan.rows), 1_000)
        let merged = plan.rows.first { $0.day == at(east, 2025, 12, 10) }
        XCTAssertEqual(merged?.updatedAt, now, "latest of the merged rows")
        XCTAssertEqual(merged?.healthWrittenSteps, 1_200, "summed")
        XCTAssertEqual(plan.movedRows, 2)
    }

    func testRestoredRowsMovedEastToWestKeepTheirDate() {
        // East to west, the old midnight is an hour BEFORE the new one: the start of ITS day here would
        // be the evening before. The nearest midnight keeps the date.
        let now = at(west, 2025, 12, 10, 20)
        let before = [DayKeyReconcile.Row(day: at(east, 2025, 12, 9), steps: 800, updatedAt: now),
                      DayKeyReconcile.Row(day: at(east, 2025, 12, 10), steps: 7_200, updatedAt: now),
                      DayKeyReconcile.Row(day: at(west, 2025, 12, 10), steps: 1_200, updatedAt: now)]
        let plan = DayKeyReconcile.plan(rows: before, samples: [], now: now, retentionDays: retention, calendar: west)
        assertInvariant(plan, before: before, calendar: west)
        XCTAssertTrue(plan.fallback)
        XCTAssertEqual(plan.rows.map(\.day), [at(west, 2025, 12, 9), at(west, 2025, 12, 10)])
        XCTAssertEqual(plan.rows.map(\.steps), [800, 8_400])
    }

    func testSamplesThatCoverOnlyPartOfTheWindowFallBackForTheWholeWindow() {
        // The 9th's samples are gone (say, never stored); the 10th's are all there.
        let now = at(east, 2025, 12, 10, 20)
        let morning = minute(at(west, 2025, 12, 10, 9), 7_200)
        let evening = minute(at(east, 2025, 12, 10, 18), 1_200)
        let before = [DayKeyReconcile.Row(day: at(west, 2025, 12, 9), steps: 800, updatedAt: now)]
            + rowsAsIngested([(morning, west), (evening, east)], updatedAt: now)
        let plan = DayKeyReconcile.plan(rows: before, samples: [morning, evening], now: now,
                                        retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertTrue(plan.fallback)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 9), plan.rows), 800)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 10), plan.rows), 8_400)
    }

    func testSamplesBeyondTheRowsAlsoFallBack() {
        // More in the samples than the rows hold: recomputing would invent steps.
        let now = at(east, 2025, 12, 10, 20)
        let s = [minute(at(east, 2025, 12, 10, 9), 7_200), minute(at(east, 2025, 12, 10, 10), 800)]
        let before = [DayKeyReconcile.Row(day: at(west, 2025, 12, 10), steps: 7_200, updatedAt: now)]
        let plan = DayKeyReconcile.plan(rows: before, samples: s, now: now, retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertTrue(plan.fallback)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 10), plan.rows), 7_200)
    }

    func testRowsOlderThanTheWindowMoveToTheNearestMidnightAndCollisionsSum() {
        let now = at(east, 2025, 12, 10, 20)
        // Two months back, the same date written in two zones; and a lone row in the old zone.
        let old = [DayKeyReconcile.Row(day: at(west, 2025, 10, 1), steps: 7_200, updatedAt: at(west, 2025, 10, 1, 23)),
                   DayKeyReconcile.Row(day: at(east, 2025, 10, 1), steps: 1_200, updatedAt: at(east, 2025, 10, 2, 1)),
                   DayKeyReconcile.Row(day: at(west, 2025, 10, 5), steps: 800, updatedAt: at(west, 2025, 10, 5, 22))]
        // Inside the window, covered by samples, split.
        let morning = minute(at(west, 2025, 12, 10, 9), 7_200)
        let evening = minute(at(east, 2025, 12, 10, 18), 1_200)
        let recent = rowsAsIngested([(morning, west), (evening, east)], updatedAt: now)
        let before = old + recent
        let plan = DayKeyReconcile.plan(rows: before, samples: [morning, evening], now: now,
                                        retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertFalse(plan.fallback, "the old rows sit outside the window and don't count against it")
        XCTAssertEqual(steps(on: at(east, 2025, 10, 1), plan.rows), 8_400)
        XCTAssertEqual(plan.rows.first { $0.day == at(east, 2025, 10, 1) }?.updatedAt, at(east, 2025, 10, 2, 1))
        XCTAssertEqual(steps(on: at(east, 2025, 10, 5), plan.rows), 800)
        XCTAssertEqual(steps(on: at(east, 2025, 12, 10), plan.rows), 8_400)
        XCTAssertEqual(plan.movedRows, 2)
        XCTAssertEqual(plan.rows.count, 3)
    }

    func testAWindowDayIsOnlyOneWhoseWholeSpanIsInsideRetention() {
        let now = at(east, 2025, 12, 10, 20)
        // now - 30 days = Nov 10 20:00; Nov 10 is partly outside, so the window opens on Nov 11.
        XCTAssertEqual(DayKeyReconcile.windowStart(now: now, retentionDays: 30, calendar: east), at(east, 2025, 11, 11))
        // Exactly at midnight, that day counts.
        XCTAssertEqual(DayKeyReconcile.windowStart(now: at(east, 2025, 12, 10), retentionDays: 30, calendar: east),
                       at(east, 2025, 11, 10))
    }

    func testTheFirstWindowDateIsMoveOnlyEvenWhenItsSamplesWerePruned() {
        // Retention trimmed the first day's early samples; its row still holds them. 114j(2): that date
        // is moved, not checked, so it can't force the rest of the window to fall back.
        let now = at(east, 2025, 12, 10, 20)
        let edge = minute(at(east, 2025, 11, 11, 18), 1_200)
        let before = [DayKeyReconcile.Row(day: at(west, 2025, 11, 11), steps: 2_000, updatedAt: now)]
        let plan = DayKeyReconcile.plan(rows: before, samples: [edge], now: now, retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertFalse(plan.fallback)
        XCTAssertEqual(steps(on: at(east, 2025, 11, 11), plan.rows), 2_000)
        XCTAssertEqual(plan.movedRows, 1)
    }

    func testARowOnTheFirstRecomputedDateWhoseSamplesAreMissingFallsBack() {
        // The second window date onward must still be accounted for by its samples.
        let now = at(east, 2025, 12, 10, 20)
        let edge = minute(at(east, 2025, 11, 12, 18), 1_200)
        let before = [DayKeyReconcile.Row(day: at(west, 2025, 11, 12), steps: 2_000, updatedAt: now)]
        let plan = DayKeyReconcile.plan(rows: before, samples: [edge], now: now, retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertTrue(plan.fallback)
        XCTAssertEqual(steps(on: at(east, 2025, 11, 12), plan.rows), 2_000)
    }

    func testNearestMidnightOfAKeyWithinHalfADay() {
        let midnight = at(east, 2025, 12, 10)
        for hours in [-11.0, -1, 0, 1, 11] {
            XCTAssertEqual(DayKeyReconcile.nearestMidnight(to: midnight.addingTimeInterval(hours * 3_600), calendar: east),
                           midnight, "offset \(hours) h")
        }
        // Next to a DST change: the 25-hour and 23-hour days keep their own midnights.
        XCTAssertEqual(DayKeyReconcile.nearestMidnight(to: at(dst, 2025, 11, 2).addingTimeInterval(3_600), calendar: dst),
                       at(dst, 2025, 11, 2))
        XCTAssertEqual(DayKeyReconcile.nearestMidnight(to: at(dst, 2025, 3, 9).addingTimeInterval(-3_600), calendar: dst),
                       at(dst, 2025, 3, 9))
    }

    func testAZoneChangeNextToADSTChangeStillConservesAndKeysByLocalDate() {
        // Written in New York across the fall-back night, read in UTC-5 (no DST).
        let samples = [minute(at(dst, 2025, 11, 1, 23, 30), 800), minute(at(dst, 2025, 11, 2, 1, 30), 200),
                       minute(at(dst, 2025, 11, 2, 23, 30), 1_200), minute(at(dst, 2025, 11, 3, 9), 7_200)]
        let now = at(east, 2025, 11, 3, 20)
        let before = rowsAsIngested(samples.map { ($0, dst) }, updatedAt: now)
        let plan = DayKeyReconcile.plan(rows: before, samples: samples, now: now, retentionDays: retention, calendar: east)
        assertInvariant(plan, before: before, calendar: east)
        XCTAssertFalse(plan.fallback)
        XCTAssertEqual(steps(on: at(east, 2025, 11, 3), plan.rows), 7_200)
    }

    // MARK: Conservation in any shape

    func testGrandTotalIsConservedAcrossGeneratedShapes() {
        var rng = SplitMix(seed: 0x5EED)
        let zones = [west, east, eastTwin, dst, Self.calendar("Asia/Kolkata"), Self.calendar("Pacific/Chatham")]
        for _ in 0..<300 {
            let now = at(east, 2025, 12, 10, 20).addingTimeInterval(Double(rng.next(upTo: 86_400)))
            var parts: [(DayKeyReconcile.Sample, Calendar)] = []
            for _ in 0..<rng.next(upTo: 40) {
                let start = now.addingTimeInterval(-Double(rng.next(upTo: 40 * 86_400)))
                let span = rng.next(upTo: 2) == 0 ? 60.0 : Double(rng.next(upTo: 900))
                parts.append((DayKeyReconcile.Sample(start: start, end: start.addingTimeInterval(span),
                                                     delta: 1 + rng.next(upTo: 254)),
                              zones[rng.next(upTo: zones.count)]))
            }
            var before = rowsAsIngested(parts, updatedAt: now)
            // Sometimes break coverage: a restored row, or a sample that lost its row.
            if rng.next(upTo: 3) == 0 {
                let key = zones[rng.next(upTo: zones.count)].startOfDay(for: now.addingTimeInterval(-Double(rng.next(upTo: 60 * 86_400))))
                if !before.contains(where: { $0.day == key }) {
                    before.append(DayKeyReconcile.Row(day: key, steps: 800, updatedAt: now))
                }
            }
            let samples = parts.map(\.0).filter { _ in rng.next(upTo: 10) != 0 }
            for cal in zones {
                let plan = DayKeyReconcile.plan(rows: before, samples: samples, now: now,
                                                retentionDays: retention, calendar: cal)
                assertInvariant(plan, before: before, calendar: cal)
                let again = DayKeyReconcile.plan(rows: plan.rows, samples: samples, now: now,
                                                 retentionDays: retention, calendar: cal)
                XCTAssertFalse(again.changed, "idempotent")
            }
        }
    }

    // MARK: Breadcrumb (114f)

    func testBreadcrumbIsCountsOnlyAndOnlyWhenSomethingChanged() {
        let morning = minute(at(west, 2025, 12, 10, 9), 7_200)
        let evening = minute(at(east, 2025, 12, 10, 18), 1_200)
        let now = at(east, 2025, 12, 10, 20)
        let before = rowsAsIngested([(morning, west), (evening, east)], updatedAt: now)
        let plan = DayKeyReconcile.plan(rows: before, samples: [morning, evening], now: now,
                                        retentionDays: retention, calendar: east)
        XCTAssertEqual(DayKeyReconcile.breadcrumb(plan),
                       "day-keys: zone change rows=2->1 recomputed=1 moved=0 fallback=no")
        let line = DayKeyReconcile.breadcrumb(plan) ?? ""
        for value in ["7200", "1200", "8400", "7,200", "8,400"] { XCTAssertFalse(line.contains(value)) }

        let fallback = DayKeyReconcile.plan(rows: before, samples: [], now: now, retentionDays: retention, calendar: east)
        XCTAssertEqual(DayKeyReconcile.breadcrumb(fallback),
                       "day-keys: zone change rows=2->1 recomputed=0 moved=1 fallback=yes")

        let noop = DayKeyReconcile.plan(rows: plan.rows, samples: [morning, evening], now: now,
                                        retentionDays: retention, calendar: east)
        XCTAssertNil(DayKeyReconcile.breadcrumb(noop))
        XCTAssertEqual(DayKeyReconcile.breadcrumb(noop, bodyAgeEntriesMoved: 3),
                       "day-keys: zone change rows=1->1 recomputed=0 moved=0 fallback=no body-age=3")
    }
}

/// A small deterministic generator, so a failing shape reproduces.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func next(upTo n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
}
