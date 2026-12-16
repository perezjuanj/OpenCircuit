import SwiftData
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// The battery widget's round c (#465, decision 117g): a strap read with an unchanged level re-stamps its
// time all the way to the widget's file, the circle's stale mark names the day of an old reading, and an
// unread device's glyph has no level. Strap traffic is the simulated strap (`FakeZeppDevice`); every key,
// id and time is synthetic.

private let fMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let fKeyHex = "00112233445566778899aabbccddeeff"

/// `HelioTransport` over `FakeZeppDevice`: deliveries are queued and handed over by `drain()`.
@MainActor
private final class StrapLink: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    var maxWriteLength = 244
    private var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []

    init(device: FakeZeppDevice) { self.device = device }

    func has(_ characteristic: ZeppCharacteristic) -> Bool {
        ![ZeppCharacteristic.firmwareRevision, .currentTime].contains(characteristic)
    }
    func canNotify(_ characteristic: ZeppCharacteristic) -> Bool {
        has(characteristic) && ![ZeppCharacteristic.hardwareRevision, .firmwareRevision, .currentTime].contains(characteristic)
    }
    func write(_ write: ZeppWrite) {
        for n in device.phoneWrote(write) { inbox.append((n.characteristic, n.bytes, false)) }
    }
    func setNotify(_ characteristic: ZeppCharacteristic, enabled: Bool) { inbox.append((characteristic, nil, enabled)) }
    func read(_ characteristic: ZeppCharacteristic) {
        if characteristic == .hardwareRevision { inbox.append((characteristic, Array("9.9.9.9".utf8), false)) }
    }
    func drain() {
        var guardCount = 0
        while !inbox.isEmpty, guardCount < 100_000 {
            guardCount += 1
            let (characteristic, bytes, enabled) = inbox.removeFirst()
            if let bytes { session?.received(characteristic, bytes) }
            else { session?.notificationStateChanged(characteristic, enabled: enabled, failed: false) }
        }
    }
}

@MainActor
private final class StubKeys: HelioKeyStoring {
    func load() -> ZeppAuthKey? { HelioKeyText.parse(fKeyHex) }
    func save(pasted text: String) throws -> Bool { true }
    func forget() {}
    var isRejected: Bool { false }
    func markRejected() {}
}

@MainActor
final class BatteryWidgetFreshnessTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: fMidnight + 12 * 3600)
    private let ownership = OwnershipOverride()
    private var containers: [ModelContainer] = []

    override func setUp() {
        super.setUp()
        ownership.install(.strapOwnsAllTime)
    }

    override func tearDown() {
        ownership.restore()
        containers.removeAll()
        super.tearDown()
    }

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func display(_ devices: [BatteryWidgetSnapshot.Device], now: Date) -> BatteryWidgetDisplay {
        BatteryWidgetDisplay.make(.init(version: BatteryWidgetSnapshot.currentVersion, writtenAt: now, devices: devices),
                                  now: now, calendar: cal, locale: Locale(identifier: "en_US_POSIX"))
    }

    private var iosDir: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }

    private func code(_ path: String) throws -> String {
        try String(contentsOf: iosDir.appendingPathComponent(path), encoding: .utf8)
            .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    // MARK: The strap's read time

    func testAStrapReadWithAnUnchangedLevelAdvancesItsReadTime() throws {
        let device = FakeZeppDevice(authKey: ZeppHex.bytes(fKeyHex)!, privateKey: Array(UInt8(0x81)...UInt8(0x98)),
                                    random: Array(UInt8(0xf0)...UInt8(0xff)), writeLength: 244)
        device.services = [(0x0000, 0), (0x0029, 0), (0x0047, 0)]
        let link = StrapLink(device: device)
        let keys = StubKeys()
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        let sink = HelioStoreSink(store: LocalStore(container.mainContext))
        let session = HelioSession(transport: link, identityID: "5B1E4C2A-0000-4000-8000-0000000B4701", key: keys.load(),
                                   keyStore: keys, sink: sink, findState: HelioFindState(),
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: false)
        link.session = session
        session.start()
        link.drain()
        let firstLevel = try XCTUnwrap(session.batteryPercent)
        let firstRead = try XCTUnwrap(session.batteryReadAt, "the battery endpoint's answer stamps its time")
        XCTAssertEqual(firstRead, clock)

        clock = clock.addingTimeInterval(45 * 60)
        session.syncHistory(manual: true)
        link.drain()
        XCTAssertGreaterThanOrEqual(session.syncsFinished, 1, "a sync ran, and the strap re-read its battery after it")
        XCTAssertEqual(session.batteryPercent, firstLevel, "the level did not change")
        XCTAssertEqual(session.batteryReadAt, clock, "an unchanged level read again is a fresh read")
    }

    func testTheFeedRecordsTheStrapOnEachRead() throws {
        let feed = try code("OpenCircuit/Widgets/BatteryWidgetPublisher.swift")
        XCTAssertTrue(feed.contains(".onChange(of: strap?.batteryReadAt) { _, _ in publishStrap() }"),
                      "an unchanged strap level never changes batteryPercent, so only the read time can trigger the re-stamp")
        XCTAssertTrue(feed.contains(".onChange(of: ring?.batteryFetchedAt) { _, _ in publishRing() }"))
    }

    func testAnUnchangedStrapLevelReadAgainRestampsTheWidgetFileWithoutAnExtraReload() throws {
        let d = UserDefaults.standard
        let keys = ["com.opencircuit.ring.activePeripheralID", HelioConnection.savedPeripheralKey]
        let before = keys.map { d.object(forKey: $0) }
        defer { for (k, v) in zip(keys, before) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } } }
        d.removeObject(forKey: keys[0])
        d.set("STRAP-UUID", forKey: keys[1])

        var file: Data?
        var reloads = 0
        let publisher = BatteryWidgetPublisher(environment: .init(
            read: { file }, write: { file = $0; return true },
            saved: { BatteryWidgetSavedDevices.current() }, reload: { reloads += 1 }))
        publisher.reconcile(now: clock, force: true)
        publisher.recordStrap(percent: 87, charging: false, now: clock)
        let afterFirst = reloads
        let later = clock.addingTimeInterval(5 * 60)
        publisher.recordStrap(percent: 87, charging: false, now: later)
        let device = try XCTUnwrap(file.flatMap(BatteryWidgetCodec.decode)?.devices.first)
        XCTAssertEqual(device.id, "STRAP-UUID")
        XCTAssertEqual(device.percent, 87)
        XCTAssertEqual(device.readAt, later, "the time is re-stamped")
        XCTAssertEqual(reloads, afterFirst, "the 15-minute reload throttle still applies")
    }

    // MARK: The circle's stale mark

    func testTheCirclesStaleMarkNamesTheDayOfAnOldReading() throws {
        let now = clock
        let ring = BatteryWidgetSnapshot.Device(id: "r", family: .ring, percent: 60, charging: nil,
                                                readAt: now.addingTimeInterval(-3 * 86_400))
        let strap = BatteryWidgetSnapshot.Device(id: "s", family: .strap, percent: 40, charging: nil,
                                                 readAt: now.addingTimeInterval(-7 * 3600))
        let rows = display([ring, strap], now: now).shownRows(.circular)
        XCTAssertEqual(rows.map(\.reading), [.stale, .stale])
        XCTAssertEqual(rows[0].staleMark, "Sep 17", "three days old: the date, not a bare time")
        XCTAssertEqual(rows[1].staleMark, rows[1].readTime, "earlier today: the time")
        XCTAssertNotEqual(rows[0].staleMark, rows[0].readTime)
        let unread = display([.init(id: "u", family: .ring, percent: nil, charging: nil, readAt: nil)], now: now)
        XCTAssertNil(unread.rows[0].staleMark)
        let views = try code("ScoresShared/BatteryWidgetViews.swift")
        XCTAssertTrue(views.contains("if row.isDimmed, let time = row.staleMark {"), "the circle draws the date-aware mark")
    }

    // MARK: An unread device's glyph

    func testAnUnreadDevicesGlyphHasNoLevelInEveryFamily() throws {
        let now = clock
        let d = display([.init(id: "r", family: .ring, percent: nil, charging: nil, readAt: nil),
                         .init(id: "s", family: .strap, percent: nil, charging: nil, readAt: nil)], now: now)
        for layout in [BatteryWidgetDisplay.Layout.small, .rectangular, .circular] {
            for row in d.shownRows(layout) {
                XCTAssertNil(BatteryWidgetDisplay.glyphPercent(row), "\(layout): no glyph level for unread")
            }
        }
        let read = display([.init(id: "r", family: .ring, percent: 0, charging: nil, readAt: now)], now: now)
        XCTAssertEqual(BatteryWidgetDisplay.glyphPercent(read.rows[0]), 0, "a real 0 % reading still fills to 0")

        // The views take the glyph's level and the text only from the two statics.
        let source = try code("ScoresShared/BatteryWidgetViews.swift")
        let views = try XCTUnwrap(source.components(separatedBy: "private enum BatteryWidgetStyle").dropFirst().first)
        XCTAssertFalse(views.contains("row.percent"), "no view reads the level directly")
        XCTAssertTrue(views.contains("BatteryWidgetDisplay.glyphPercent(row)"))
        for banned in ["?? 0", "?? Optional", "Optional(0)"] {
            XCTAssertFalse(views.contains(banned), "views contain \(banned)")
        }
    }
}
