import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// The Body age tile and its inputs (#426, decision 105). SYNTHETIC values on fixed past days.
final class BodyAgeTileTests: XCTestCase {

    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private var day0: Date { cal.date(from: DateComponents(year: 2025, month: 6, day: 30))! }
    private func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: day0)! }

    private func entry(_ n: Int, shown: Double, age: Int = 40) -> BodyAgeHistoryEntry {
        BodyAgeHistoryEntry(date: day(n), rawEstimate: shown, shown: shown, rhr: 55, pa: 3.75, sex: .male, age: age)
    }

    private var isEnglish: Bool { (Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("en") }

    // MARK: Tile model

    func testTheTileShowsTheNewestShownValueAndTheYearsAgainstTheRealAge() throws {
        let younger = BodyAgeSummary(state: .normal, realAge: 40, entries: [entry(-1, shown: 38), entry(0, shown: 36.6)])
        XCTAssertEqual(younger.yearsDelta, -3)
        let model = BodyAgeTileModel(younger)
        XCTAssertEqual(model.valueText, "37")
        XCTAssertNil(model.gateText)
        let older = BodyAgeSummary(state: .normal, realAge: 40, entries: [entry(0, shown: 42.4)])
        XCTAssertEqual(older.yearsDelta, 2)
        try XCTSkipUnless(isEnglish)
        XCTAssertEqual(model.deltaText, "3 years younger than your age")
        XCTAssertEqual(model.accessibilityLabel, "Body age 37, 3 years younger than your age, estimate")
        XCTAssertEqual(BodyAgeTileModel(older).deltaText, "2 years older than your age")
    }

    func testNoNumberWhileAgeOrSexIsNotSet() {
        for gate in [BodyAge.Gate.ageNotSet, .sexNotSet] {
            let s = BodyAgeSummary(state: .gated(gate), realAge: nil, entries: [entry(0, shown: 36)])
            XCTAssertNil(s.shown)
            XCTAssertNil(BodyAgeTileModel(s).valueText)
            XCTAssertTrue(s.tileAvailable, "the tile shows and says what to set (105h)")
            XCTAssertEqual(BodyAgeTileModel(s).gateText, BodyAgeCopy.tileGate(gate))
        }
    }

    /// Decision 105h: a tester on the live build looked for Body age in Edit Today and found nothing,
    /// because the tile only existed once the gates passed. Every state now has a tile.
    func testTheTileShowsInEveryStateWithWhatItIsStillWaitingFor() {
        let fresh = BodyAgeSummary(state: .gated(.restingHRDays(8)), realAge: 40, entries: [])
        XCTAssertTrue(fresh.tileAvailable, "no value yet: the tile still shows")
        XCTAssertNil(BodyAgeTileModel(fresh).valueText)
        XCTAssertEqual(BodyAgeTileModel(fresh).gateText, BodyAgeCopy.tileGate(.restingHRDays(8)))
        let noActivity = BodyAgeSummary(state: .gated(.activityDays(3)), realAge: 40, entries: [])
        XCTAssertTrue(noActivity.tileAvailable)
        XCTAssertEqual(BodyAgeTileModel(noActivity).gateText, BodyAgeCopy.tileGate(.activityDays(3)))
        let staleEmpty = BodyAgeSummary(state: .gated(.stale), realAge: 40, entries: [])
        XCTAssertTrue(staleEmpty.tileAvailable)
        let normal = BodyAgeSummary(state: .normal, realAge: 40, entries: [entry(0, shown: 39)])
        XCTAssertTrue(normal.tileAvailable)
        let stale = BodyAgeSummary(state: .gated(.stale), realAge: 40, entries: [entry(-9, shown: 39)])
        XCTAssertTrue(stale.tileAvailable)
        XCTAssertNotNil(BodyAgeTileModel(stale).gateText, "the stale value is marked")
        XCTAssertEqual(BodyAgeTileModel(stale).valueText, "39")
    }

    func testEveryBodyAgeStateListsTheEditTodayRow() {
        let l = TodayLayout.standard
        let states: [BodyAgeSummary.State] = [.normal, .gated(.ageNotSet), .gated(.sexNotSet), .gated(.stale),
                                              .gated(.restingHRDays(0)), .gated(.activityDays(0))]
        for state in states {
            let s = BodyAgeSummary(state: state, realAge: 40, entries: [])
            let available = TodayTileAvailability(stress: false, pai: false, bodyAge: s.tileAvailable)
            XCTAssertTrue(l.editableTiles(available: available).contains(.bodyAge), "\(state)")
        }
    }

    func testTheAvailabilityGatesTheEditTodayRow() {
        let l = TodayLayout.standard
        XCTAssertFalse(l.editableTiles(available: .init(stress: false, pai: false, bodyAge: false)).contains(.bodyAge))
        XCTAssertTrue(l.editableTiles(available: .init(stress: false, pai: false, bodyAge: true)).contains(.bodyAge))
        XCTAssertEqual(TodayTileID(rawValue: "bodyAge"), .bodyAge)
        XCTAssertNil(TodayTileID.bodyAge.metric)
    }

    func testTheChartTakesTheLast90Days() {
        let s = BodyAgeSummary(state: .normal, realAge: 40, entries: (-120...0).map { entry($0, shown: 40) })
        let chart = s.chartEntries(now: day(0).addingTimeInterval(3600), calendar: cal)
        XCTAssertEqual(chart.count, 90)
        XCTAssertEqual(chart.last?.date, day(0))
    }

    // MARK: Ownership (decision 29)

    /// A device-switch day: the ring and the strap both hold heart rate for the whole day, but each reading
    /// counts only for the device that owned its time, so nothing is counted twice.
    func testASwitchDaysReadingsAreNotCountedTwice() {
        let switchAt = day(-3).addingTimeInterval(12 * 3600)
        let log = DeviceOwnershipLog(entries: [.init(family: .zeppOS, since: switchAt)])
        let strap = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "00000000-0000-4000-8000-00000000BA6E")
        var rows: [(deviceID: String, sample: QuantitySample)] = []
        for hour in stride(from: 0, to: 24, by: 1) {
            let t = day(-3).addingTimeInterval(Double(hour) * 3600)
            rows.append((SyncDeviceID.ringConn.rawValue, QuantitySample(kind: .heartRate, start: t, value: 60)))
            rows.append((strap.rawValue, QuantitySample(kind: .heartRate, start: t, value: 70)))
        }
        let owned = BodyAgeLoader.owned(rows, ownership: log)
        XCTAssertEqual(owned.count, 24, "one reading per hour, not two")
        XCTAssertTrue(owned.filter { $0.start < switchAt }.allSatisfy { $0.value == 60 }, "the ring's own morning")
        XCTAssertTrue(owned.filter { $0.start >= switchAt }.allSatisfy { $0.value == 70 }, "the strap's own afternoon")
        // A ring-only install keeps every row, as before.
        XCTAssertEqual(BodyAgeLoader.owned(rows, ownership: DeviceOwnershipLog()).count, 48)
    }

    // MARK: Compute

    private func profile(age: Int? = 40, sex: BiologicalSex? = .male) -> BodyAgeLoader.Profile {
        BodyAgeLoader.Profile(age: age, sex: sex,
                              profile: UserProfile(age: age ?? 35, weightKg: 70, heightCm: 175, sex: sex ?? .male, manualMaxHR: nil),
                              zoneSettings: .standard, goals: GoalHistory.Goals(), nextWake: nil)
    }

    /// 20 days of synthetic sleep heart rate (resting HR) and steps, with a 30-minute brisk session
    /// every other day.
    private func inputs(days: Int = 20) -> BodyAgeLoader.Inputs {
        var hr: [HRSample] = []
        var steps: [Date: Int] = [:]
        var inBed: [DateInterval] = []
        var nights: [SleepNeed.Night] = []
        for n in (-days)...0 {
            let d = day(n)
            let bed = DateInterval(start: d.addingTimeInterval(-2 * 3600), end: d.addingTimeInterval(6 * 3600))
            inBed.append(bed)
            nights.append(SleepNeed.Night(wake: bed.end, inBedStart: bed.start, sleepOnset: bed.start, asleepMin: 450))
            for m in stride(from: 0.0, to: 8 * 60, by: 5) {
                hr.append(HRSample(bpm: 54, start: bed.start.addingTimeInterval(m * 60), end: bed.start.addingTimeInterval(m * 60 + 300)))
            }
            for m in stride(from: 9 * 60.0, to: 21 * 60, by: 10) {
                hr.append(HRSample(bpm: 75, start: d.addingTimeInterval(m * 60), end: d.addingTimeInterval(m * 60 + 600)))
            }
            if n % 2 == 0 {
                for m in stride(from: 18 * 60.0, to: 18 * 60 + 30, by: 1) {
                    hr.append(HRSample(bpm: 130, start: d.addingTimeInterval(m * 60), end: d.addingTimeInterval(m * 60 + 60)))
                }
            }
            steps[d] = 8000
        }
        return BodyAgeLoader.Inputs(hr: hr, reportedRHR: [], stepsByDay: steps, stepWindows: [], inBed: inBed,
                                    nights: nights, naps: [], nightlyHRV: [:], activityIntervals: [], workouts: [])
    }

    func testTheBackfillStoresEveryDayTheSamplesSupportOldestFirst() {
        let now = day(0).addingTimeInterval(20 * 3600)
        let result = BodyAgeLoader.compute(inputs(), profile: profile(), history: [], now: now, calendar: cal)
        XCTAssertEqual(result.summary.state, .normal)
        XCTAssertTrue(result.changed)
        let entries = result.summary.entries
        XCTAssertFalse(entries.isEmpty)
        XCTAssertEqual(entries.map(\.date), entries.map(\.date).sorted())
        XCTAssertEqual(entries.last?.date, day(0))
        XCTAssertEqual(entries.first?.shown, entries.first.map { BodyAge.clamp($0.rawEstimate, age: 40) })
        // Run again on the same data: nothing changes, nothing is written.
        let again = BodyAgeLoader.compute(inputs(), profile: profile(), history: entries, now: now, calendar: cal)
        XCTAssertFalse(again.changed)
    }

    func testAnUnsetProfileStoresNothing() {
        let now = day(0).addingTimeInterval(20 * 3600)
        let result = BodyAgeLoader.compute(inputs(), profile: profile(age: nil), history: [], now: now, calendar: cal)
        XCTAssertEqual(result.summary.state, .gated(.ageNotSet))
        XCTAssertTrue(result.summary.entries.isEmpty)
        XCTAssertNil(result.summary.shown)
    }

    func testTooFewRestingHRDaysAreGatedWithTheCount() {
        let now = day(0).addingTimeInterval(20 * 3600)
        let result = BodyAgeLoader.compute(inputs(days: 7), profile: profile(), history: [], now: now, calendar: cal)
        XCTAssertEqual(result.summary.state, .gated(.restingHRDays(8)))
    }
}
