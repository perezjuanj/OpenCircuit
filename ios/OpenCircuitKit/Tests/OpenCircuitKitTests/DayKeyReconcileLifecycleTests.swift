import XCTest
@testable import OpenCircuitKit

/// Decision 114k(2): the re-key across the app's lifecycle, not one plan over raw split rows. Each
/// reconcile sees rows an EARLIER reconcile rewrote (moved or recomputed), with prunes and wipes in
/// between, the way the app runs: every ingest first reconciles when the zone differs from the one
/// recorded, then keys its row in the zone in force. At every reconcile: plan(plan(x)) == plan(x),
/// exact conservation, one row per local date. Seeded and deterministic; all fixtures synthetic.
final class DayKeyReconcileLifecycleTests: XCTestCase {

    private static let retention = 30

    private static func calendar(_ id: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: id)!
        return c
    }

    /// The app's day rows and step samples, as the producers and the trigger leave them.
    private final class Lifecycle {
        var rows: [Date: DayKeyReconcile.Row] = [:]
        var samples: [DayKeyReconcile.Sample] = []
        var recordedZone: String?
        var lastPlan: DayKeyReconcile.Plan?
        var failures: [String] = []

        /// The trigger: nothing when the zone is the one recorded; otherwise plan, check, apply, record.
        func reconcile(now: Date, zone: String) {
            guard recordedZone != zone else { return }
            let cal = DayKeyReconcileLifecycleTests.calendar(zone)
            let input = Array(rows.values)
            let plan = DayKeyReconcile.plan(rows: input, samples: samples, now: now,
                                            retentionDays: DayKeyReconcileLifecycleTests.retention, calendar: cal)
            let total: ([DayKeyReconcile.Row]) -> Int = { $0.reduce(0) { $0 + $1.steps } }
            if total(plan.rows) != total(input) { failures.append("conservation at \(now)") }
            let dates = plan.rows.map { cal.dateComponents([.year, .month, .day], from: $0.day) }
            if Set(dates).count != dates.count { failures.append("two rows for one date at \(now)") }
            if plan.changed, plan.rows.contains(where: { cal.startOfDay(for: $0.day) != $0.day }) {
                failures.append("a key that is not a local midnight at \(now)")
            }
            let again = DayKeyReconcile.plan(rows: plan.rows, samples: samples, now: now,
                                             retentionDays: DayKeyReconcileLifecycleTests.retention, calendar: cal)
            if again.changed || again.rows != plan.rows { failures.append("not idempotent at \(now) in \(zone)") }
            lastPlan = plan
            rows = Dictionary(uniqueKeysWithValues: plan.rows.map { ($0.day, $0) })
            recordedZone = zone
        }

        /// One strap minute at `t`, ingested at its end in `zone` (keyed by its start's day).
        func strap(_ t: Date, zone: String, steps: Int) {
            reconcile(now: t.addingTimeInterval(60), zone: zone)
            let key = DayKeyReconcileLifecycleTests.calendar(zone).startOfDay(for: t)
            rows[key, default: DayKeyReconcile.Row(day: key, steps: 0, updatedAt: t)].steps += steps
            samples.append(DayKeyReconcile.Sample(start: t, end: t.addingTimeInterval(60), delta: steps))
        }

        /// One ring reading arriving at `end` in `zone`: keyed by its arrival's day, its window floored
        /// to that day's start.
        func ring(from: Date, end: Date, zone: String, steps: Int) {
            reconcile(now: end, zone: zone)
            let key = DayKeyReconcileLifecycleTests.calendar(zone).startOfDay(for: end)
            rows[key, default: DayKeyReconcile.Row(day: key, steps: 0, updatedAt: end)].steps += steps
            samples.append(DayKeyReconcile.Sample(start: max(from, key), end: end, delta: steps))
        }

        /// `pruneExpiredSamples`.
        func prune(now: Date, zone: String) {
            let cutoff = DayKeyReconcileLifecycleTests.calendar(zone).date(byAdding: .day, value: -30, to: now)!
            samples.removeAll { $0.start < cutoff }
        }

        /// A wipe-restore: the rollups come back, every sample before `t` does not.
        func wipe(before t: Date) { samples.removeAll { $0.start < t } }

        /// The launch: prune, then reconcile.
        func launch(now: Date, zone: String) {
            prune(now: now, zone: zone)
            reconcile(now: now, zone: zone)
        }

        /// Sum of the stored samples whose last instant falls on `day` in `zone`.
        func samplesOn(_ day: Date, zone: String) -> Int {
            let cal = DayKeyReconcileLifecycleTests.calendar(zone)
            return samples.filter { cal.startOfDay(for: $0.lastInstant) == day }.reduce(0) { $0 + $1.delta }
        }
    }

    // MARK: A fixed shape (114k(2))

    /// A restored store (no samples before the restore), a trip east to west that has to fall back
    /// (the window's rows outrun its samples), then home again within the retention window, with
    /// every sample since the restore still stored. The return trip recomputes, and today is exactly
    /// its samples.
    func testReturningHomeAfterATripThatFellBackRecomputesToday() {
        let east = "America/Bogota", west = "America/Regina"
        let e = Self.calendar(east), w = Self.calendar(west)
        let life = Lifecycle()
        func hourly(_ zone: String, from: Date, to: Date) {
            var t = from
            while t < to { life.strap(t, zone: zone, steps: 100); t = t.addingTimeInterval(3_600) }
        }
        let restore = e.date(from: DateComponents(year: 2025, month: 10, day: 20, hour: 9))!
        hourly(east, from: e.date(from: DateComponents(year: 2025, month: 9, day: 1))!, to: restore)
        life.wipe(before: restore)
        let leave = w.date(from: DateComponents(year: 2025, month: 11, day: 5, hour: 15))!
        hourly(east, from: restore, to: leave)
        let home = e.date(from: DateComponents(year: 2025, month: 11, day: 28, hour: 15))!
        hourly(west, from: leave, to: home)
        XCTAssertEqual(life.recordedZone, west)
        let now = e.date(from: DateComponents(year: 2025, month: 11, day: 28, hour: 20))!
        hourly(east, from: home, to: now)

        XCTAssertEqual(life.failures, [])
        XCTAssertEqual(life.lastPlan?.fallback, false, "the trip home recomputes")
        let today = e.startOfDay(for: now)
        XCTAssertEqual(life.rows[today]?.steps, life.samplesOn(today, zone: east))
        XCTAssertEqual(life.rows[today]?.steps, 2_000)
    }

    // MARK: The property over seeded itineraries (114k(2))

    func testEveryReconcileAcrossSeededItinerariesIsIdempotentConservingAndOneRowPerDate() {
        let near = ["America/Regina", "America/Bogota", "America/Chicago", "America/New_York", "America/Phoenix"]
        let far = near + ["America/Lima", "Europe/London", "Asia/Tokyo", "Pacific/Kiritimati", "Pacific/Pago_Pago",
                          "Asia/Kolkata", "Australia/Lord_Howe", "America/Santiago"]
        var rng = SplitMix64(seed: 0x0114_C0DE)
        var reconciles = 0
        var failing: [String] = []
        for run in 0..<100 {
            let life = Lifecycle()
            let end = Date(timeIntervalSince1970: 1_700_000_000 + Double(rng.next(upTo: 50_000_000)))
            var t = end.addingTimeInterval(-Double(20 + rng.next(upTo: 31)) * 86_400)
            let pool = run % 2 == 0 ? near : far
            var zone = pool[rng.next(upTo: pool.count)]
            let wipes = rng.next(upTo: 6) == 0
            let ring = rng.next(upTo: 2) == 0
            while t < end {
                if rng.next(upTo: 120) == 0 { zone = pool[rng.next(upTo: pool.count)] }
                if rng.next(upTo: 80) == 0 { life.launch(now: t, zone: zone) }
                if wipes && rng.next(upTo: 900) == 0 { life.wipe(before: t) }
                let gap = Double(600 + rng.next(upTo: 4_800))
                let steps = 1 + rng.next(upTo: 3)
                if ring {
                    life.ring(from: t, end: t.addingTimeInterval(min(gap, 900)), zone: zone, steps: steps)
                } else {
                    life.strap(t, zone: zone, steps: steps)
                }
                t = t.addingTimeInterval(gap)
            }
            if life.lastPlan != nil { reconciles += 1 }
            if !life.failures.isEmpty { failing.append("run \(run): \(life.failures.prefix(2))") }
        }
        XCTAssertGreaterThan(reconciles, 50, "the itineraries change zone")
        XCTAssertEqual(failing, [])
    }
}

/// Decision 114k(4): the reload after a re-key passes the debounce like a finished sync, but it is its
/// own reason, so `ContentView.loadTrends` doesn't bump `SyncRevision` (only `.syncFinished` does).
final class DayKeyRekeyTrendsReloadTests: XCTestCase {
    func testAReKeyReloadIsNeverDebouncedAndIsNotASyncFinish() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(TrendsRefreshPolicy.shouldReload(reason: .storeRekeyed, lastLoadedAt: now, now: now))
        XCTAssertTrue(TrendsRefreshPolicy.shouldReload(reason: .storeRekeyed, lastLoadedAt: nil, now: now))
        XCTAssertNotEqual(TrendsRefreshPolicy.Reason.storeRekeyed, .syncFinished)
        XCTAssertFalse(TrendsRefreshPolicy.shouldReload(reason: .foregrounded, lastLoadedAt: now, now: now))
    }
}

/// A small deterministic generator, so a failing itinerary reproduces.
private struct SplitMix64 {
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
