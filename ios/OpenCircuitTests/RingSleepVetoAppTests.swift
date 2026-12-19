import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 120d (#482), the app side: the `sleep-veto` breadcrumb reaches the activity-log and
// diagnostics exports within its budget, and both staging runs in `RingSession` record it (a
// `RingSession` needs a real `CBPeripheral`, so the wiring is read from the source with comments
// stripped). Every fixture is synthetic.

@MainActor
final class RingSleepVetoAppTests: XCTestCase {
    private let suite = "RingSleepVetoAppTests"
    private var defaults: UserDefaults!
    private let utc = TimeZone(identifier: "UTC")!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func at(_ s: String) -> Date {
        MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc).date(from: "2025-\(s)")!
    }

    private func scope(blockEnd: String, kept: Bool, remnant: String? = nil) -> BulkSleep.NightScope {
        BulkSleep.NightScope(records: [],
                             vetoes: [SleepVeto(gate: .hr, start: at("02-10 23:00"), end: at(blockEnd), vitals: 84, kept: kept)],
                             declinedRemnantStart: remnant.map(at))
    }

    func testTheSleepVetoBreadcrumbReachesBothExportsOncePerNight() {
        let observability = ObservabilityStore(defaults)
        // The same night re-staged on three drains as it grows: one line, plus the remnant's.
        RingSleepVetoBreadcrumbs.record(scope(blockEnd: "02-11 05:00", kept: true, remnant: "02-10 03:30"),
                                        into: observability, defaults: defaults, timeZone: utc, at: at("02-11 05:10"))
        RingSleepVetoBreadcrumbs.record(scope(blockEnd: "02-11 06:00", kept: true, remnant: "02-10 03:30"),
                                        into: observability, defaults: defaults, timeZone: utc, at: at("02-11 06:10"))
        RingSleepVetoBreadcrumbs.record(scope(blockEnd: "02-11 06:30", kept: true),
                                        into: observability, defaults: defaults, timeZone: utc, at: at("02-11 06:40"))
        let records = observability.metricRecords().filter { $0.source == RingSleepVetoBreadcrumbs.source }
        XCTAssertEqual(records.map(\.detail), ["gate=hr block=23:00-05:00 vitals=84 kept=yes",
                                               "remnant declined start=03:30"])

        let activity = ActivityLogExport.machineLines(periodLabel: "24h", records: [], metricRecords: records,
                                                      now: at("02-11 08:00"), timeZone: utc)
        XCTAssertTrue(activity.contains("[2025-02-11 05:10] sleep-veto: gate=hr block=23:00-05:00 vitals=84 kept=yes"), "\(activity)")

        let fmt = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
        let diagnostics = DiagnosticsReport.historyDrainSection(records) { $0.map(fmt.string(from:)) ?? "—" }
        XCTAssertTrue(diagnostics.contains("  2025-02-11 05:10  sleep-veto  gate=hr block=23:00-05:00 vitals=84 kept=yes"), "\(diagnostics)")
        XCTAssertTrue(diagnostics.contains("  2025-02-11 05:10  sleep-veto  remnant declined start=03:30"), "\(diagnostics)")
    }

    func testNothingJudgedRecordsNothing() {
        let observability = ObservabilityStore(defaults)
        RingSleepVetoBreadcrumbs.record(BulkSleep.NightScope(records: [], vetoes: [], declinedRemnantStart: nil),
                                        into: observability, defaults: defaults, timeZone: utc, at: at("02-11 07:00"))
        XCTAssertTrue(observability.metricRecords().isEmpty)
        XCTAssertNil(defaults.data(forKey: RingSleepVetoBreadcrumbs.budgetKey))
    }

    func testBothStagingRunsRecordTheBreadcrumbFromTheScopeTheyStage() throws {
        let text = try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("BLE/RingSession.swift"),
                              encoding: .utf8)
        let source = PointerWalkTripwire.stripComments(text)
        for function in ["commitDrainedRecords", "restageFromArchive"] {
            let body = try XCTUnwrap(PointerWalkTripwire.body(of: function, in: source), function)
            XCTAssertTrue(body.contains("BulkSleep.latestNight(from: union, temperatures: temps)"), function)
            XCTAssertTrue(body.contains("RingSleepVetoBreadcrumbs.record(nightScope, into: observability)"), function)
            XCTAssertTrue(body.contains("let nightRecords = nightScope.records"), function)
        }
        // Decision 120i(4): the sleep-edit recompute keeps master's base, with the backstop off.
        let edit = try XCTUnwrap(PointerWalkTripwire.body(of: "applySleepEdit", in: source))
        XCTAssertTrue(edit.contains("declinesStaleRemnant: false"), "applySleepEdit")
    }
}
