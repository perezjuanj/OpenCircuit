import SwiftUI
import UIKit
import WidgetKit
import XCTest
@testable import OpenCircuit

/// The wearable battery widget (#465, decision 117): the snapshot codec, the states the widget draws,
/// which devices are in the file, what the app writes and when it asks for a redraw, and that the
/// extension only reads the file. SYNTHETIC inputs only.
final class BatteryWidgetTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private lazy var noon = cal.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12))!
    private let ring = BatteryWidgetSnapshot.SavedDevice(id: "ring-A", family: .ring)
    private let strap = BatteryWidgetSnapshot.SavedDevice(id: "strap-B", family: .strap)

    private func device(_ saved: BatteryWidgetSnapshot.SavedDevice, pct: Int?, charging: Bool? = nil,
                        ago: TimeInterval = 60) -> BatteryWidgetSnapshot.Device {
        .init(id: saved.id, family: saved.family, percent: pct, charging: charging,
              readAt: pct == nil ? nil : noon.addingTimeInterval(-ago))
    }

    private func snapshot(_ devices: [BatteryWidgetSnapshot.Device]) -> BatteryWidgetSnapshot {
        .init(version: BatteryWidgetSnapshot.currentVersion, writtenAt: noon, devices: devices)
    }

    private func display(_ s: BatteryWidgetSnapshot?, at: Date? = nil) -> BatteryWidgetDisplay {
        BatteryWidgetDisplay.make(s, now: at ?? noon, calendar: cal, locale: Locale(identifier: "en_US_POSIX"))
    }

    // MARK: Codec

    func testRoundTripKeepsEveryDeviceAndState() throws {
        let snap = snapshot([device(ring, pct: 76, charging: true), device(strap, pct: nil)])
        let data = try XCTUnwrap(BatteryWidgetCodec.encode(snap))
        XCTAssertEqual(BatteryWidgetCodec.decode(data), snap)
        let empty = snapshot([])
        XCTAssertEqual(BatteryWidgetCodec.decode(try XCTUnwrap(BatteryWidgetCodec.encode(empty))), empty)
    }

    func testUnknownLevelIsAbsentInTheFileNeverZero() throws {
        let data = try XCTUnwrap(BatteryWidgetCodec.encode(snapshot([device(strap, pct: nil)])))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entry = try XCTUnwrap((object["devices"] as? [[String: Any]])?.first)
        XCTAssertNil(entry["pct"])
        XCTAssertNil(entry["at"])
    }

    func testDecoderRejectsUnknownVersionExtraKeysAndGarbage() throws {
        let good = try XCTUnwrap(BatteryWidgetCodec.encode(snapshot([device(ring, pct: 50), device(strap, pct: 40)])))
        XCTAssertNotNil(BatteryWidgetCodec.decode(good))
        func mutated(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
            change(&object)
            return try JSONSerialization.data(withJSONObject: object)
        }
        func deviceEdit(_ edit: @escaping (inout [String: Any]) -> Void) throws -> Data {
            try mutated { object in
                var devices = object["devices"] as! [[String: Any]]
                edit(&devices[0])
                object["devices"] = devices
            }
        }
        XCTAssertNil(BatteryWidgetCodec.decode(try mutated { $0["v"] = 2 }))
        XCTAssertNil(BatteryWidgetCodec.decode(try mutated { $0["v"] = 0 }))
        XCTAssertNil(BatteryWidgetCodec.decode(try mutated { $0.removeValue(forKey: "v") }))
        XCTAssertNil(BatteryWidgetCodec.decode(try mutated { $0["extra"] = 1 }))
        XCTAssertNil(BatteryWidgetCodec.decode(try mutated { $0["devices"] = "none" }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["extra"] = true }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["pct"] = 101 }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["pct"] = -1 }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["pct"] = "50" }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0.removeValue(forKey: "at") }), "a level with no time")
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0.removeValue(forKey: "pct") }), "a time with no level")
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["family"] = "watch" }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["id"] = "  " }))
        XCTAssertNil(BatteryWidgetCodec.decode(try deviceEdit { $0["id"] = "strap-B" }), "two entries with one id")
        XCTAssertNil(BatteryWidgetCodec.decode(try mutated {
            $0["devices"] = (0..<(BatteryWidgetSnapshot.maxDevices + 1)).map { ["id": "d\($0)", "family": "ring"] }
        }), "more devices than can be saved")
        // An unread device claims nothing else.
        let unread = try XCTUnwrap(BatteryWidgetCodec.encode(snapshot([device(ring, pct: nil)])))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: unread) as? [String: Any])
        var devices = object["devices"] as! [[String: Any]]
        devices[0]["charging"] = true
        object["devices"] = devices
        XCTAssertNil(BatteryWidgetCodec.decode(try JSONSerialization.data(withJSONObject: object)))
        for junk in ["", "{}", "[]", "null", "not json", "{\"v\":1}"] {
            XCTAssertNil(BatteryWidgetCodec.decode(Data(junk.utf8)), junk)
        }
        XCTAssertNil(BatteryWidgetCodec.decode(Data(good.prefix(good.count / 2))))
    }

    func testTheTwoSnapshotsAreNotInterchangeable() throws {
        let battery = try XCTUnwrap(BatteryWidgetCodec.encode(snapshot([device(ring, pct: 50)])))
        XCTAssertNil(ScoresWidgetCodec.decode(battery))
        XCTAssertNotEqual(ScoresWidgetKind.all.first, BatteryWidgetKind.battery)
        XCTAssertFalse(ScoresWidgetKind.all.contains(BatteryWidgetKind.battery), "the Today scores reloads leave this kind alone")
    }

    // MARK: States

    func testNoSnapshotAndNoDevicesAreTheirOwnStates() {
        XCTAssertEqual(display(nil).state, .notWritten)
        XCTAssertTrue(display(nil).rows.isEmpty)
        XCTAssertEqual(display(snapshot([])).state, .noDevices)
        XCTAssertTrue(display(snapshot([])).rows.isEmpty)
    }

    func testSavedButNeverReadDrawsNoLevelAtAll() throws {
        let rows = display(snapshot([device(strap, pct: nil)])).rows
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.reading, .unread)
        XCTAssertNil(row.percent, "unknown is never drawn as 0")
        XCTAssertFalse(row.isLow)
        XCTAssertNil(row.asOf)
        XCTAssertFalse(row.spoken.contains("0"))
        XCTAssertEqual(row.spoken, "Strap, Not read yet")
    }

    func testCurrentReadingShowsLevelAndAsOf() throws {
        let row = try XCTUnwrap(display(snapshot([device(ring, pct: 76, ago: 3600)])).rows.first)
        XCTAssertEqual(row.reading, .current)
        XCTAssertEqual(row.percent, 76)
        XCTAssertFalse(row.isDimmed)
        XCTAssertFalse(row.isLow)
        XCTAssertEqual(row.label, "Ring")
        XCTAssertNotNil(row.asOf)
        XCTAssertTrue(try XCTUnwrap(row.asOf).contains("11:00"))
    }

    func testStaleAfterSixHoursAndNotBefore() throws {
        XCTAssertEqual(BatteryWidgetSnapshot.staleAfter, 6 * 3600)
        let edge = try XCTUnwrap(display(snapshot([device(ring, pct: 60, ago: 6 * 3600)])).rows.first)
        XCTAssertEqual(edge.reading, .current, "exactly six hours is still current")
        let late = try XCTUnwrap(display(snapshot([device(ring, pct: 60, ago: 6 * 3600 + 1)])).rows.first)
        XCTAssertEqual(late.reading, .stale)
        XCTAssertTrue(late.isDimmed)
        XCTAssertEqual(late.percent, 60, "a stale level is still the last known one")
        XCTAssertNotNil(late.asOf)
        XCTAssertTrue(display(snapshot([device(ring, pct: 60, ago: 7 * 3600)])).rows[0].spoken.contains("As of"))
        // A reading from another day names the day too.
        let old = try XCTUnwrap(display(snapshot([device(ring, pct: 60, ago: 30 * 3600)])).rows.first)
        XCTAssertNotEqual(old.asOf, display(snapshot([device(ring, pct: 60, ago: 7 * 3600)])).rows[0].asOf)
    }

    func testReadingFromTheFutureIsNotCurrent() throws {
        let row = try XCTUnwrap(display(snapshot([device(ring, pct: 60, ago: -3600)])).rows.first)
        XCTAssertEqual(row.reading, .stale)
    }

    func testRedrawDatesAreEachReadingsStaleMoment() {
        let s = snapshot([device(ring, pct: 60, ago: 3600), device(strap, pct: 40, ago: 7200), device(.init(id: "x", family: .ring), pct: nil)])
        let dates = BatteryWidgetDisplay.changeDates(s, after: noon)
        XCTAssertEqual(dates, [noon.addingTimeInterval(-7200 + 6 * 3600), noon.addingTimeInterval(-3600 + 6 * 3600)])
        XCTAssertTrue(BatteryWidgetDisplay.changeDates(s, after: noon.addingTimeInterval(12 * 3600)).isEmpty)
    }

    func testLowUsesTheTodayPillsThreshold() throws {
        XCTAssertEqual(BatteryLevelThreshold.low, 20)
        for pct in [0, 1, 19, 20, 21, 50, 100] {
            for charging in [false, true] {
                let row = try XCTUnwrap(display(snapshot([device(ring, pct: pct, charging: charging)])).rows.first)
                let pill = TodayDeviceSummary(device: .ringConn, link: .up, battery: pct, charging: charging)
                XCTAssertEqual(row.isLow, pill.isLow, "\(pct)% charging=\(charging)")
            }
        }
        XCTAssertTrue(try XCTUnwrap(display(snapshot([device(ring, pct: 20)])).rows.first).isLow)
        XCTAssertFalse(try XCTUnwrap(display(snapshot([device(ring, pct: 21)])).rows.first).isLow)
        XCTAssertFalse(try XCTUnwrap(display(snapshot([device(ring, pct: 10, charging: true)])).rows.first).isLow)
    }

    func testChargingIsKnownOnlyForACurrentReading() throws {
        let current = try XCTUnwrap(display(snapshot([device(ring, pct: 63, charging: true)])).rows.first)
        XCTAssertTrue(current.charging)
        XCTAssertTrue(current.spoken.contains("charging"))
        let stale = try XCTUnwrap(display(snapshot([device(ring, pct: 63, charging: true, ago: 8 * 3600)])).rows.first)
        XCTAssertFalse(stale.charging, "a stale reading doesn't claim the device is still on the charger")
        let unknown = try XCTUnwrap(display(snapshot([device(ring, pct: 63, charging: nil)])).rows.first)
        XCTAssertFalse(unknown.charging)
    }

    func testEveryDeviceGetsARowInOrder() {
        let s = snapshot([device(strap, pct: nil), device(ring, pct: 80), device(.init(id: "ring-2", family: .ring), pct: 15)])
        let rows = display(s).rows
        XCTAssertEqual(rows.map(\.id), ["strap-B", "ring-A", "ring-2"])
        XCTAssertEqual(rows.map(\.label), ["Strap", "Ring", "Ring"])
        XCTAssertEqual(rows.map(\.percent), [nil, 80, 15])
        XCTAssertEqual(display(s).primary?.id, "ring-A", "the circle shows the first device with a level")
    }

    func testLabelsAreFamilyWordsNotProductNames() {
        for family in BatteryWidgetFamily.allCases {
            let label = family.label.lowercased()
            for banned in ["ringconn", "amazfit", "helio", "zepp", "whoop", "oura"] {
                XCTAssertFalse(label.contains(banned))
            }
        }
        XCTAssertEqual(BatteryWidgetFamily.ring.label, "Ring")
        XCTAssertEqual(BatteryWidgetFamily.strap.label, "Strap")
    }

    // MARK: Which devices are in the file

    func testReconcileKeepsReadingsAddsUnreadAndDropsForgotten() {
        let previous = snapshot([device(ring, pct: 70), device(strap, pct: 55)])
        let both = BatteryWidgetSnapshot.reconciled(previous: previous, saved: [ring, strap], now: noon)
        XCTAssertEqual(both.devices, previous.devices)
        let forgotten = BatteryWidgetSnapshot.reconciled(previous: previous, saved: [ring], now: noon)
        XCTAssertEqual(forgotten.devices.map(\.id), ["ring-A"])
        XCTAssertEqual(forgotten.devices.first?.percent, 70)
        let fresh = BatteryWidgetSnapshot.reconciled(previous: forgotten, saved: [ring, strap], now: noon)
        XCTAssertNil(fresh.devices.last?.percent, "a device saved again starts unread, not with its old level")
        XCTAssertEqual(BatteryWidgetSnapshot.reconciled(previous: previous, saved: [], now: noon).devices, [])
        let renamed = BatteryWidgetSnapshot.reconciled(previous: previous, saved: [.init(id: "ring-A", family: .strap)], now: noon)
        XCTAssertNil(renamed.devices.first?.percent, "the same id in another family is another device")
        let dup = BatteryWidgetSnapshot.reconciled(previous: nil, saved: [ring, ring, .init(id: "", family: .ring)], now: noon)
        XCTAssertEqual(dup.devices.map(\.id), ["ring-A"])
    }

    func testRecordingNeedsASavedDeviceAndAPercentage() {
        let base = snapshot([device(ring, pct: nil)])
        XCTAssertNil(base.recording(id: "nobody", percent: 50, charging: nil, at: noon, now: noon))
        XCTAssertNil(base.recording(id: "ring-A", percent: 101, charging: nil, at: noon, now: noon))
        XCTAssertNil(base.recording(id: "ring-A", percent: -1, charging: nil, at: noon, now: noon))
        XCTAssertEqual(base.recording(id: "ring-A", percent: 0, charging: false, at: noon, now: noon)?.devices.first?.percent, 0,
                       "a real 0 % reading is kept")
    }

    // MARK: What the app writes

    @MainActor
    private final class Harness {
        var file: Data?
        var saved: [BatteryWidgetSnapshot.SavedDevice]
        var reloads = 0
        var writeWorks = true
        lazy var publisher = BatteryWidgetPublisher(environment: .init(
            read: { [unowned self] in file },
            write: { [unowned self] data in if writeWorks { file = data }; return writeWorks },
            saved: { [unowned self] in saved },
            reload: { [unowned self] in reloads += 1 }))
        init(saved: [BatteryWidgetSnapshot.SavedDevice]) { self.saved = saved }
        var decoded: BatteryWidgetSnapshot? { file.flatMap(BatteryWidgetCodec.decode) }
    }

    @MainActor
    func testEverySavedDeviceIsWrittenNotJustTheFirst() throws {
        let h = Harness(saved: [ring, strap])
        h.publisher.reconcile(now: noon)
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 71, charging: false, now: noon)
        h.publisher.record(deviceID: "strap-B", family: .strap, percent: 33, charging: true, now: noon.addingTimeInterval(60))
        let snap = try XCTUnwrap(h.decoded)
        XCTAssertEqual(snap.devices.map(\.id), ["ring-A", "strap-B"])
        XCTAssertEqual(snap.devices.map(\.percent), [71, 33])
        XCTAssertEqual(snap.devices.map(\.charging), [false, true])
        XCTAssertEqual(snap.devices[1].readAt, noon.addingTimeInterval(60))
    }

    @MainActor
    func testADeviceThatIsNotSavedGetsNoEntry() {
        let h = Harness(saved: [ring])
        h.publisher.record(deviceID: "strap-B", family: .strap, percent: 50, charging: nil, now: noon)
        XCTAssertNil(h.file, "nothing is written for a device that isn't saved")
        h.publisher.record(deviceID: "ring-A", family: .strap, percent: 50, charging: nil, now: noon)
        XCTAssertNil(h.file, "the saved id under the wrong family is not that device")
    }

    @MainActor
    func testAForgottenDeviceLeavesTheFileAndTheWidgetReloads() throws {
        let h = Harness(saved: [ring, strap])
        h.publisher.reconcile(now: noon, force: true)
        h.publisher.record(deviceID: "strap-B", family: .strap, percent: 40, charging: nil, now: noon)
        h.saved = [ring]
        let before = h.reloads
        h.publisher.reconcile(now: noon.addingTimeInterval(30), force: true)
        XCTAssertEqual(try XCTUnwrap(h.decoded).devices.map(\.id), ["ring-A"])
        XCTAssertGreaterThan(h.reloads, before, "a changed device list reloads at once")
        h.saved = []
        h.publisher.reconcile(now: noon.addingTimeInterval(40))
        XCTAssertEqual(try XCTUnwrap(h.decoded).devices, [])
        XCTAssertEqual(display(h.decoded).state, .noDevices)
    }

    @MainActor
    func testSavingADeviceWritesItUnreadAndReloads() throws {
        let h = Harness(saved: [])
        h.publisher.reconcile(now: noon, force: true)
        XCTAssertEqual(try XCTUnwrap(h.decoded).devices, [])
        h.saved = [strap]
        h.publisher.reconcile(now: noon.addingTimeInterval(5))
        let device = try XCTUnwrap(h.decoded?.devices.first)
        XCTAssertEqual(device.id, "strap-B")
        XCTAssertNil(device.percent)
        XCTAssertEqual(h.reloads, 2)
    }

    @MainActor
    func testReloadsAreAtMostOnePerQuarterHourUnlessTheListChanged() {
        let h = Harness(saved: [ring])
        h.publisher.reconcile(now: noon, force: true)                                  // list changed: reload 1
        XCTAssertEqual(h.reloads, 1)
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 80, charging: nil, now: noon.addingTimeInterval(60))
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 79, charging: nil, now: noon.addingTimeInterval(120))
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 78, charging: nil, now: noon.addingTimeInterval(14 * 60))
        XCTAssertEqual(h.reloads, 1, "three level changes inside 15 minutes reload nothing more")
        XCTAssertEqual(h.decoded?.devices.first?.percent, 78, "the file still has the newest level")
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 77, charging: nil, now: noon.addingTimeInterval(15 * 60))
        XCTAssertEqual(h.reloads, 2)
        h.saved = [ring, strap]
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 76, charging: nil, now: noon.addingTimeInterval(16 * 60))
        h.publisher.reconcile(now: noon.addingTimeInterval(17 * 60), force: true)
        XCTAssertEqual(h.reloads, 3, "a device list change inside the window reloads at once")
    }

    @MainActor
    func testAFreshReadWithAnUnchangedLevelRestampsTheTimeWithoutAnExtraReload() throws {
        let h = Harness(saved: [ring])
        h.publisher.reconcile(now: noon, force: true)
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 60, charging: false, now: noon)
        let reloads = h.reloads
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 60, charging: false, now: noon.addingTimeInterval(5 * 60))
        XCTAssertEqual(h.decoded?.devices.first?.readAt, noon.addingTimeInterval(5 * 60), "the time is re-stamped")
        XCTAssertEqual(h.reloads, reloads, "the reload throttle still applies")
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 60, charging: false, now: noon.addingTimeInterval(16 * 60))
        XCTAssertEqual(h.decoded?.devices.first?.readAt, noon.addingTimeInterval(16 * 60))
        XCTAssertEqual(h.reloads, reloads + 1)
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 60, charging: true, now: noon.addingTimeInterval(17 * 60))
        XCTAssertEqual(h.decoded?.devices.first?.charging, true)
    }

    @MainActor
    func testAFailedWriteReloadsNothing() {
        let h = Harness(saved: [ring])
        h.writeWorks = false
        h.publisher.reconcile(now: noon, force: true)
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 50, charging: nil, now: noon)
        XCTAssertEqual(h.reloads, 0)
        XCTAssertNil(h.file)
    }

    @MainActor
    func testAGarbageFileIsReplacedNotTrusted() throws {
        let h = Harness(saved: [ring])
        h.file = Data("garbage".utf8)
        h.publisher.record(deviceID: "ring-A", family: .ring, percent: 50, charging: nil, now: noon)
        XCTAssertEqual(try XCTUnwrap(h.decoded).devices.first?.percent, 50)
    }

    func testTheSavedFamilyIsExhaustiveOverTheDevices() {
        for choice in ActiveDeviceChoice.allCases {
            let family = BatteryWidgetSavedDevices.family(choice)
            XCTAssertEqual(family == .ring, choice == .ringConn)
        }
    }

    // MARK: Round b (decision 117f)

    func testLowIsNeverDrawnForAReadingTakenWhileCharging() throws {
        for ago: TimeInterval in [60, 8 * 3600] {
            let row = try XCTUnwrap(display(snapshot([device(ring, pct: 10, charging: true, ago: ago)])).rows.first)
            XCTAssertFalse(row.isLow, "10 % on the charger, \(ago) s ago")
            XCTAssertFalse(row.spoken.contains("low"))
        }
        let stale = try XCTUnwrap(display(snapshot([device(ring, pct: 10, charging: false, ago: 8 * 3600)])).rows.first)
        XCTAssertTrue(stale.isLow, "a stale low reading that was not charging is still low")
        XCTAssertTrue(try XCTUnwrap(display(snapshot([device(ring, pct: 10, charging: nil)])).rows.first).isLow)
    }

    func testUnreadShowsTheDashInEveryFamilyNeverZero() throws {
        let d = display(snapshot([device(ring, pct: nil), device(strap, pct: nil)]))
        for layout in [BatteryWidgetDisplay.Layout.small, .rectangular, .circular] {
            let rows = d.shownRows(layout)
            XCTAssertEqual(rows.count, 2)
            for row in rows {
                XCTAssertNil(row.percent)
                XCTAssertEqual(BatteryWidgetDisplay.levelText(row), TodayScoresWords.missing, "\(layout)")
                XCTAssertFalse(BatteryWidgetDisplay.levelText(row).contains("0"))
            }
        }
        XCTAssertEqual(BatteryWidgetDisplay.levelText(try XCTUnwrap(display(snapshot([device(ring, pct: 0)])).rows.first)),
                       BatteryWidgetDisplay.percentText(0), "a real 0 % reading still reads 0 %")
    }

    func testViewsDrawLevelsOnlyThroughTheStaticLevelText() throws {
        let views = try code("ScoresShared/BatteryWidgetViews.swift")
        XCTAssertEqual(views.components(separatedBy: "percentText(").count - 1, 2, "its definition and levelText")
        XCTAssertGreaterThanOrEqual(views.components(separatedBy: "BatteryWidgetDisplay.levelText(").count - 1, 3)
        XCTAssertFalse(views.contains("?? 0"))
    }

    func testCircleShowsTheTwoMostRecentlyReadDevices() {
        let third = BatteryWidgetSnapshot.SavedDevice(id: "ring-3", family: .ring)
        let s = snapshot([device(ring, pct: 50, ago: 5000), device(strap, pct: 40, ago: 100), device(third, pct: 30, ago: 900)])
        XCTAssertEqual(display(s).shownRows(.circular).map(\.id), ["strap-B", "ring-3"], "kept in the snapshot's order")
        XCTAssertEqual(display(s).shownRows(.small).count, 3)
        let withUnread = snapshot([device(ring, pct: nil), device(strap, pct: 40, ago: 100), device(third, pct: 30, ago: 900)])
        XCTAssertEqual(display(withUnread).shownRows(.circular).map(\.id), ["strap-B", "ring-3"], "a never-read device ranks last")
        let one = snapshot([device(ring, pct: nil), device(strap, pct: nil)])
        XCTAssertEqual(display(one).shownRows(.circular).map(\.id), ["ring-A", "strap-B"])
        XCTAssertEqual(display(nil).shownRows(.circular), [])
    }

    func testCurrentReadingsCarryTheirTimeForRectangularAndSmall() throws {
        let row = try XCTUnwrap(display(snapshot([device(ring, pct: 76, ago: 3600)])).rows.first)
        XCTAssertEqual(row.reading, .current)
        XCTAssertTrue(try XCTUnwrap(row.readTime).contains("11:00"))
        XCTAssertNotNil(row.asOf)
        let views = try code("ScoresShared/BatteryWidgetViews.swift")
        XCTAssertTrue(views.contains("row.readTime"), "the rectangular view draws the time of a current reading")
        XCTAssertTrue(views.contains("row.asOf ?? BatteryWidgetDisplay.notReadText"), "the small view draws it for every read row")
    }

    func testChargingAndLowAreMarkedByShapesNotOnlyColour() throws {
        let views = try code("ScoresShared/BatteryWidgetViews.swift")
        XCTAssertGreaterThanOrEqual(views.components(separatedBy: "KeylineMark(name: \"plug\"").count - 1, 2, "plug in level and circle")
        XCTAssertGreaterThanOrEqual(views.components(separatedBy: "KeylineMark(name: \"circle-alert\"").count - 1, 2, "alert in level and circle")
        let yml = FileManager.default.fileExists(atPath: iosDir.appendingPathComponent("ScoresWidget/Assets.xcassets/Keyline/circle-alert.imageset/circle-alert.svg").path)
        XCTAssertTrue(yml, "the extension carries the alert glyph")
    }

    // MARK: The live saved list and the feed's mapping

    private static let ringKey = "com.opencircuit.ring.activePeripheralID"
    private static let strapKey = HelioConnection.savedPeripheralKey

    /// Runs `body` with the two saved-device defaults keys set as given, then restores whatever was there.
    @MainActor
    private func withSavedKeys(ring: String?, strap: String?, _ body: () throws -> Void) rethrows {
        let d = UserDefaults.standard
        let keys = [Self.ringKey, Self.strapKey]
        let before = keys.map { d.object(forKey: $0) }
        defer { for (k, v) in zip(keys, before) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } } }
        for (k, v) in zip(keys, [ring, strap]) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
        try body()
    }

    @MainActor
    func testLiveSavedDevicesListsRingAndStrapAndForgettingDropsIt() {
        withSavedKeys(ring: "RING-UUID", strap: "STRAP-UUID") {
            XCTAssertEqual(BatteryWidgetSavedDevices.current(),
                           [.init(id: "RING-UUID", family: .ring), .init(id: "STRAP-UUID", family: .strap)])
            UserDefaults.standard.removeObject(forKey: Self.strapKey)
            XCTAssertEqual(BatteryWidgetSavedDevices.current(), [.init(id: "RING-UUID", family: .ring)])
            UserDefaults.standard.removeObject(forKey: Self.ringKey)
            XCTAssertEqual(BatteryWidgetSavedDevices.current(), [])
        }
        withSavedKeys(ring: nil, strap: "STRAP-UUID") {
            XCTAssertEqual(BatteryWidgetSavedDevices.current(), [.init(id: "STRAP-UUID", family: .strap)])
        }
        withSavedKeys(ring: "", strap: "") {
            XCTAssertEqual(BatteryWidgetSavedDevices.current(), [], "an empty id is no device")
        }
    }

    @MainActor
    func testFeedFilesEachSessionUnderItsOwnSavedDevice() throws {
        try withSavedKeys(ring: "RING-UUID", strap: "STRAP-UUID") {
            var file: Data?
            let publisher = BatteryWidgetPublisher(environment: .init(
                read: { file }, write: { file = $0; return true },
                saved: { BatteryWidgetSavedDevices.current() }, reload: {}))
            publisher.reconcile(now: noon, force: true)
            publisher.recordRing(percent: 71, charging: false, now: noon)
            publisher.recordStrap(percent: 33, charging: true, now: noon)
            var snap = try XCTUnwrap(file.flatMap(BatteryWidgetCodec.decode))
            XCTAssertEqual(snap.devices.map(\.id), ["RING-UUID", "STRAP-UUID"])
            XCTAssertEqual(snap.devices.map(\.family), [.ring, .strap])
            XCTAssertEqual(snap.devices.map(\.percent), [71, 33])
            // The strap is forgotten: its next reading is ignored and the list drops it.
            UserDefaults.standard.removeObject(forKey: Self.strapKey)
            publisher.recordStrap(percent: 32, charging: nil, now: noon.addingTimeInterval(60))
            snap = try XCTUnwrap(file.flatMap(BatteryWidgetCodec.decode))
            XCTAssertEqual(snap.devices.map(\.percent), [71, 33], "a forgotten strap gets no new reading")
            publisher.reconcile(now: noon.addingTimeInterval(120), force: true)
            snap = try XCTUnwrap(file.flatMap(BatteryWidgetCodec.decode))
            XCTAssertEqual(snap.devices.map(\.id), ["RING-UUID"])
        }
    }

    // MARK: The extension only reads the file

    private var iosDir: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: iosDir.appendingPathComponent(path), encoding: .utf8)
            .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    func testWidgetSideNeverTalksBluetoothOrReadsAnythingButTheSnapshot() throws {
        let files = ["ScoresShared/BatteryWidgetSnapshot.swift", "ScoresShared/BatteryWidgetViews.swift",
                     "ScoresWidget/ScoresWidgetBundle.swift"]
        for path in files {
            let source = try code(path)
            for banned in ["CoreBluetooth", "CBCentralManager", "RingScanner", "RingSession", "HelioConnection",
                           "HelioSession", "import OpenCircuitKit", "HealthKit", "HKHealthStore", "SwiftData",
                           "UserDefaults", "URLSession", "Keychain", "SecItem", "ModelContext"] {
                XCTAssertFalse(source.contains(banned), "\(path) mentions \(banned)")
            }
        }
        // The one thing the provider reads is the battery snapshot file, through the strict codec.
        let bundle = try code("ScoresWidget/ScoresWidgetBundle.swift")
        let provider = try XCTUnwrap(bundle.components(separatedBy: "struct BatteryProvider").dropFirst().first?
            .components(separatedBy: "struct WearableBatteryWidget").first)
        XCTAssertEqual(provider.components(separatedBy: "Data(contentsOf:").count - 1, 1)
        XCTAssertTrue(provider.contains("ScoresWidgetAppGroup.batterySnapshotURL"))
        XCTAssertTrue(provider.contains("BatteryWidgetCodec.decode"))
        XCTAssertFalse(provider.contains("snapshotURL, let data") && provider.contains("ScoresWidgetAppGroup.snapshotURL"),
                       "the battery provider doesn't read the Today scores file")
        // The views draw the display model; nothing in them derives a level.
        let views = try code("ScoresShared/BatteryWidgetViews.swift").replacingOccurrences(of: " ", with: "")
        XCTAssertFalse(views.contains("percent+") || views.contains("percent-") || views.contains("percent*Double"),
                       "no arithmetic on a stored level")
        // The widget's tap target is Today.
        XCTAssertGreaterThanOrEqual(views.components(separatedBy: "widgetURL(ScoresQuickLink.url(.today))").count - 1, 3)
        // It is registered in the existing extension's bundle, with no new target.
        XCTAssertTrue(bundle.contains("WearableBatteryWidget()"))
        let yml = try String(contentsOf: iosDir.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertEqual(yml.components(separatedBy: "type: app-extension").count - 1, 2, "WorkoutWidget and ScoresWidget only")
    }

    func testTheTodayScoresSnapshotAndItsCodecAreUntouched() throws {
        let source = try code("ScoresShared/ScoresWidgetSnapshot.swift")
        XCTAssertFalse(source.contains("battery"), "the Today scores snapshot knows nothing of the battery")
        XCTAssertEqual(ScoresWidgetSnapshot.currentVersion, 1)
        XCTAssertEqual(ScoresWidgetCodec.topLevelKeys, ["v", "at", "sleep", "recovery", "strain"])
        XCTAssertNotEqual(ScoresWidgetAppGroup.snapshotURL, ScoresWidgetAppGroup.batterySnapshotURL)
    }

    // MARK: Drawing

    private let sizes: [(name: String, family: String, size: CGSize)] = [
        ("small", "small", CGSize(width: 170, height: 170)),
        ("small-min", "small", CGSize(width: 141, height: 141)),
        ("rect", "rect", CGSize(width: 170, height: 78)),
        ("rect-min", "rect", CGSize(width: 136, height: 64)),
        ("circ", "circ", CGSize(width: 76, height: 76)),
        ("circ-min", "circ", CGSize(width: 62, height: 62)),
    ]

    @MainActor
    private func render(_ display: BatteryWidgetDisplay, family: String, size: CGSize, dark: Bool,
                        mode: WidgetRenderingMode = .fullColor) -> UIImage? {
        let content: AnyView
        switch family {
        case "small": content = AnyView(BatteryWidgetSmallView(display: display).padding(16))
        case "rect": content = AnyView(BatteryWidgetRectangularView(display: display).padding(8))
        default: content = AnyView(BatteryWidgetCircularView(display: display).padding(6))
        }
        let framed = content
            .frame(width: size.width, height: size.height)
            .background(family == "small" ? Color(.secondarySystemBackground) : Color.gray.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: family == "circ" ? size.width / 2 : 22))
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.widgetRenderingMode, mode)
            // The lock screen flattens vibrant and accented widgets to one tone: drop the colour too.
            .saturation(mode == .fullColor ? 1 : 0)
            .padding(8)
            .background(dark ? Color.black : Color.white)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 3
        return renderer.uiImage
    }

    /// Every family x state x appearance draws. With `OC_BATTERY_SHOTS_DIR` set (`TEST_RUNNER_` prefix on
    /// xcodebuild) each render is also written there as a PNG for review.
    @MainActor
    func testEveryFamilyAndStateRenders() throws {
        let states: [(String, BatteryWidgetSnapshot?)] = [
            ("not-written", nil),
            ("no-device", snapshot([])),
            ("unread", snapshot([device(strap, pct: nil), device(ring, pct: nil)])),
            ("current", snapshot([device(ring, pct: 76, ago: 600), device(strap, pct: 58, ago: 300)])),
            ("stale", snapshot([device(ring, pct: 64, ago: 9 * 3600), device(strap, pct: 41, ago: 8 * 3600)])),
            ("low", snapshot([device(ring, pct: 14, ago: 600), device(strap, pct: 9, ago: 300)])),
            ("charging", snapshot([device(ring, pct: 63, charging: true, ago: 120), device(strap, pct: 88, charging: true, ago: 60)])),
            ("mixed", snapshot([device(ring, pct: 100, ago: 60), device(strap, pct: nil)])),
            ("one-ring", snapshot([device(ring, pct: 76, ago: 600)])),
            ("low-stale-charging", snapshot([device(ring, pct: 12, charging: true, ago: 9 * 3600), device(strap, pct: 12, ago: 9 * 3600)])),
            ("three", snapshot([device(ring, pct: 50, ago: 5000), device(strap, pct: 40, ago: 100), device(.init(id: "r3", family: .ring), pct: 30, ago: 900)])),
        ]
        let dir = ProcessInfo.processInfo.environment["OC_BATTERY_SHOTS_DIR"]
        if let dir { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        var drawn = 0
        for (name, snap) in states {
            let d = display(snap)
            for (sizeName, family, size) in sizes {
                for (dark, mode, modeName) in [(false, WidgetRenderingMode.fullColor, "light"), (true, .fullColor, "dark"),
                                                (true, .vibrant, "vibrant"), (true, .accented, "accented")] {
                    let image = try XCTUnwrap(render(d, family: family, size: size, dark: dark, mode: mode), "\(name) \(sizeName)")
                    XCTAssertGreaterThan(image.size.width, 0)
                    drawn += 1
                    if let dir, let png = image.pngData() {
                        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(sizeName)-\(name)-\(modeName).png"))
                    }
                }
            }
        }
        XCTAssertEqual(drawn, states.count * sizes.count * 4)
    }
}
