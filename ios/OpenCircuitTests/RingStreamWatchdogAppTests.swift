import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 111 (#442), the app side: the `stream-watchdog:` breadcrumb reaches both exports, the
// watchdog's wiring in `RingSession` (a `RingSession` needs a real `CBPeripheral`, so the wiring is
// read from the source with comments stripped), what `notStreaming` still gates and no longer
// gates, and the new line's translations. Every fixture is synthetic.

@MainActor
final class RingStreamWatchdogAppTests: XCTestCase {
    private let suite = "RingStreamWatchdogAppTests"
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
        MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc).date(from: "2026-\(s)")!
    }

    private static func source(_ file: String) -> String {
        let text = try? String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8)
        return PointerWalkTripwire.stripComments(text ?? "")
    }

    private static func body(_ function: String, in file: String) -> String? {
        PointerWalkTripwire.body(of: function, in: source(file))
    }

    // MARK: 111d: the breadcrumb

    func testTheStreamWatchdogBreadcrumbReachesTheActivityLogAndTheDiagnosticsExports() {
        let observability = ObservabilityStore(defaults)
        RingStreamWatchdogBreadcrumbs.record(.probeAnswered, into: observability, at: at("10-14 20:05"))
        RingStreamWatchdogBreadcrumbs.record(.stillSilent, into: observability, at: at("10-14 20:30"))
        RingStreamWatchdogBreadcrumbs.record(.suppressedActivity, into: observability, at: at("10-14 20:45"))
        let records = observability.metricRecords()

        let activity = ActivityLogExport.machineLines(periodLabel: "24h", records: [], metricRecords: records,
                                                      now: at("10-14 22:00"), timeZone: utc)
        XCTAssertTrue(activity.contains("[2026-10-14 20:05] stream-watchdog: probe-answered"), "\(activity)")
        XCTAssertTrue(activity.contains("[2026-10-14 20:30] stream-watchdog: still-silent"), "\(activity)")
        XCTAssertTrue(activity.contains("[2026-10-14 20:45] stream-watchdog: suppressed-activity"), "\(activity)")

        let fmt = MachineFormat.dateFormatter("yyyy-MM-dd HH:mm", timeZone: utc)
        let diagnostics = DiagnosticsReport.historyDrainSection(records) { $0.map(fmt.string(from:)) ?? "—" }
        XCTAssertTrue(diagnostics.contains("  2026-10-14 20:05  stream-watchdog  probe-answered"), "\(diagnostics)")
        XCTAssertTrue(diagnostics.contains("  2026-10-14 20:30  stream-watchdog  still-silent"), "\(diagnostics)")
        XCTAssertTrue(diagnostics.contains("  2026-10-14 20:45  stream-watchdog  suppressed-activity"), "\(diagnostics)")
    }

    // MARK: 111a/b/g: the watchdog's wiring (the sequence itself is `RingStreamWatchdogDriverTests`)

    func testStartStreamWatchdogIsThinAndHandsTheSequenceToTheKitDriver() throws {
        let body = try XCTUnwrap(Self.body("startStreamWatchdog", in: "BLE/RingSession.swift"))
        XCTAssertTrue(body.contains("driver.run()"))
        for forbidden in ["for ", "while ", "Task.sleep", "switch ", "notStreaming", "write("] {
            XCTAssertFalse(body.contains(forbidden), "the loop lives in the Kit driver: \(forbidden)")
        }
    }

    func testTheProbeIsOneNonWalkingStatusQueryBehindTheOneWriterGuard() throws {
        let body = try XCTUnwrap(Self.body("makeStreamWatchdog", in: "BLE/RingSession.swift"))
        XCTAssertEqual(body.components(separatedBy: "write(").count - 1, 1, "exactly one write")
        XCTAssertTrue(body.contains("self?.write(Command.statusQuery)"), "D0 00 00 never walks the pointer (102b)")
        XCTAssertFalse(body.contains("Command.fetch"), "a bare 07 00 00 can move the resume pointer")
        // 111g(c): the same guard as the other `d0` writers.
        let busy = try XCTUnwrap(body.range(of: "linkBusy:"))
        let guardText = String(body[busy.lowerBound...].prefix(400))
        for term in ["self.syncTask == nil", "!self.syncing", "!self.monitoring", "!self.livePreparing",
                     "!self.workoutHolding", "!self.calibrationCapturing"] {
            XCTAssertTrue(guardText.contains(term), "linkBusy lacks \(term)")
        }
    }

    func testTheDriverIsPerSessionSoTheProbeIsPerConnection() {
        let whole = Self.source("BLE/RingSession.swift")
        XCTAssertEqual(whole.components(separatedBy: "makeStreamWatchdog()").count - 1, 2,
                       "one declaration, one lazy per-session property")
        XCTAssertTrue(whole.contains("@ObservationIgnored private lazy var streamWatchdog = makeStreamWatchdog()"))
    }

    func testNotStreamingIsOnlySetByTheDriverEffectOrASubscribeFailure() throws {
        let body = try XCTUnwrap(Self.body("makeStreamWatchdog", in: "BLE/RingSession.swift"))
        XCTAssertEqual(body.components(separatedBy: "self?.notStreaming = true").count - 1, 1)
        XCTAssertTrue(body.contains("setNotStreaming:"))
        let whole = Self.source("BLE/RingSession.swift")
        XCTAssertEqual(whole.components(separatedBy: "self.notStreaming = true").count - 1, 1,
                       "the notify-subscribe failure, unchanged")
        // Flagging replaces the quiet line.
        let flag = try XCTUnwrap(body.range(of: "setNotStreaming:"))
        XCTAssertTrue(String(body[flag.lowerBound...].prefix(200)).contains("self?.ringActivityQuiet = false"))
    }

    func testTheActivityQuestionIsAskedOfThisRingAtTheTimeOfTheDecision() throws {
        let body = try XCTUnwrap(Self.body("makeStreamWatchdog", in: "BLE/RingSession.swift"))
        XCTAssertTrue(body.contains("let ring = peripheral.identifier.uuidString"), "this ring's markers only")
        let hook = try XCTUnwrap(body.range(of: "activityRemaining:"))
        let text = String(body[hook.lowerBound...].prefix(300))
        XCTAssertTrue(text.contains("RingActivityEventLedger.load()"), "the ledger is read at each decision")
        XCTAssertTrue(text.contains("now: Date()"))
        XCTAssertTrue(body.contains("setActivityQuiet:"))
    }

    func testADataFrameClearsBothFlagsAndTellsTheDriver() {
        let source = Self.source("BLE/RingSession.swift")
        XCTAssertTrue(source.contains("if self.notStreaming { self.notStreaming = false }"))
        XCTAssertTrue(source.contains("if self.ringActivityQuiet { self.ringActivityQuiet = false }"))
        XCTAssertTrue(source.contains("self.streamWatchdog.noteDataFrame()"))
    }

    func testTheBreadcrumbHookRecordsThroughTheExportedStore() throws {
        let body = try XCTUnwrap(Self.body("makeStreamWatchdog", in: "BLE/RingSession.swift"))
        XCTAssertTrue(body.contains("RingStreamWatchdogBreadcrumbs.record(outcome, into: self.observability)"))
    }

    // MARK: 111c: Sync is no longer blocked by notStreaming; Measure still is

    func testManualSyncAndPullToRefreshAreNotBlockedByNotStreaming() throws {
        let force = try XCTUnwrap(Self.body("forceSync", in: "ContentView.swift"))
        XCTAssertTrue(force.contains("session.syncHistory(manual: true)"))
        XCTAssertFalse(force.contains("notStreaming"), "pull-to-refresh no longer reads notStreaming")
        XCTAssertTrue(force.contains("guard !session.syncing, !session.monitoring else { return }"))

        let view = Self.source("ContentView.swift")
        let button = try XCTUnwrap(view.range(of: "String(localized: \"Sync from Ring\")"))
        let tail = String(view[button.upperBound...])
        let disabled = try XCTUnwrap(tail.range(of: ".disabled("))
        let block = String(tail[disabled.lowerBound...]).components(separatedBy: "\n\n")[0]
        XCTAssertTrue(block.contains("session?.ready != true"), block)
        XCTAssertTrue(block.contains("session?.syncing == true"), block)
        XCTAssertTrue(block.contains("session?.monitoring == true"), block)
        XCTAssertFalse(block.contains("notStreaming"), "the Sync button's disabled list: \(block)")
    }

    func testMeasureAndLiveHeartRateGatingStillReadNotStreaming() {
        XCTAssertTrue(Self.source("Dashboard/VitalMeasure.swift").contains("if syncing || notStreaming || calibrationCapturing { return true }"))
        XCTAssertTrue(Self.source("Dashboard/VitalMeasureCard.swift").contains("f.notStreaming = session.notStreaming"))
        XCTAssertTrue(Self.source("Wearable/AutoLiveHeartRateOnOpen.swift").contains("session.ready && !session.notStreaming"))
    }

    func testDeviceAttentionStillReadsNotStreaming() {
        XCTAssertTrue(Self.source("ContentView.swift").contains("notStreaming: session?.notStreaming == true,"))
    }

    func testTheNeutralLineIsInTheConnectionCardAndTheWarningWinsOverIt() throws {
        let view = Self.source("ContentView.swift")
        XCTAssertTrue(view.contains("if connected, session?.notStreaming != true, session?.ringActivityQuiet == true { ringActivityQuietHint }"))
        let hint = try XCTUnwrap(Self.body("ringActivityQuietHint", in: "ContentView.swift"))
        XCTAssertFalse(hint.contains(".orange"), "a neutral line, not the warning colour")
        XCTAssertTrue(hint.contains("The ring is tracking an activity, so it sends less until that ends. Your data catches up afterwards."))
    }

    // MARK: Localization (en / de / es)

    private func value(_ key: String, _ lang: String) throws -> String {
        let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj")
        let b = try XCTUnwrap(Bundle(path: path))
        let v = b.localizedString(forKey: key, value: "\u{0}", table: nil)
        XCTAssertNotEqual(v, "\u{0}", "\(lang) has no value for \(key)")
        return v
    }

    func testTheNeutralLineIsTranslated() throws {
        let key = "The ring is tracking an activity, so it sends less until that ends. Your data catches up afterwards."
        let de = try value(key, "de"), es = try value(key, "es")
        XCTAssertNotEqual(de, key)
        XCTAssertNotEqual(es, key)
        XCTAssertTrue(de.localizedCaseInsensitiveContains("ring"), de)
        XCTAssertTrue(de.localizedCaseInsensitiveContains("aktivität"), de)
        XCTAssertTrue(es.localizedCaseInsensitiveContains("anillo"), es)
        XCTAssertTrue(es.localizedCaseInsensitiveContains("actividad"), es)
        XCTAssertFalse(de.contains("Sie "), "du register")
    }

    func testTheEnglishLineIsTheSourceLiteralAndHasCatalogEntries() throws {
        let catalog = try CatalogSource.strings("OpenCircuit/Localizable.xcstrings")
        let key = "The ring is tracking an activity, so it sends less until that ends. Your data catches up afterwards."
        let entry = try XCTUnwrap(catalog[key])
        XCTAssertNotNil(CatalogSource.localization(entry, "de"))
        XCTAssertNotNil(CatalogSource.localization(entry, "es"))
    }
}
