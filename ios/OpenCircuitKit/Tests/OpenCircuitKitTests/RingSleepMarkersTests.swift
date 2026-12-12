import XCTest
@testable import OpenCircuitKit

/// The ring's overnight `0x10` `07`/`08` event-log entries, banked for the diagnostics export only
/// (`RingSleepMarkers`). Every frame and night below is SYNTHETIC: rounded times, no health values.
final class RingSleepMarkersTests: XCTestCase {

    private let utcCal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// A past October day at `h:m` UTC, `day` 1...31.
    private func at(_ day: Int, _ h: Int, _ m: Int = 0) -> Date {
        utcCal.date(from: DateComponents(year: 2026, month: 10, day: day, hour: h, minute: m))!
    }

    private func cursor(_ d: Date) -> UInt32 { UInt32(Int(d.timeIntervalSince1970) - Command.syncEpoch) }

    private func event(_ value: UInt8, _ d: Date, type: UInt8 = 0x10) -> RingEvent {
        RingEvent(type: type, value: value, cursor: cursor(d))
    }

    /// `50 00 <hidden>` + 6-byte entries, as the ring sends them.
    private func frame(_ events: [RingEvent], hidden: UInt8 = 0) -> [UInt8] {
        var out: [UInt8] = [0x50, 0x00, hidden]
        for e in events {
            out += [e.type, e.value,
                    UInt8(e.cursor >> 24 & 0xff), UInt8(e.cursor >> 16 & 0xff),
                    UInt8(e.cursor >> 8 & 0xff), UInt8(e.cursor & 0xff)]
        }
        return out
    }

    private func fmt(_ d: Date) -> String {
        let c = utcCal.dateComponents([.day, .hour, .minute], from: d)
        return String(format: "%02d %02d:%02d", c.day!, c.hour!, c.minute!)
    }

    // MARK: what gets banked

    func testOnlyTheOvernightMarkersAreBankedNotActivityOrModeEntries() throws {
        let f = try XCTUnwrap(RingEventLog.decodeFrame(frame([
            event(0x07, at(10, 23)), event(0x08, at(11, 7)),
            event(0x0f, at(11, 10)), event(0x0a, at(11, 11)),       // activity: its own ledger
            event(0x21, at(11, 12), type: 0x15),                    // mode transition
        ])))
        var ledger = RingSleepMarkerLedger()
        ledger.merge(f, ring: "A", now: at(11, 12))
        XCTAssertEqual(ledger.markers(ring: "A").map(\.value), [0x07, 0x08])
    }

    func testTheActivityLedgerIsUnchangedByTheMarkers() throws {
        // The elevated-HR gate reads only `0f`/`0a`: banking 07/08 elsewhere must not leak into it.
        let f = try XCTUnwrap(RingEventLog.decodeFrame(frame([event(0x07, at(10, 23)), event(0x08, at(11, 7))])))
        var activity = RingActivityEventLedger()
        activity.merge(f, ring: "A", now: at(11, 8))
        XCTAssertTrue(activity.sessions(now: at(11, 8)).isEmpty)
        XCTAssertEqual(activity.events["A"] ?? [], [], "no 07/08 in the activity ledger")
    }

    func testARepeatedFrameAddsNothing() throws {
        let f = try XCTUnwrap(RingEventLog.decodeFrame(frame([event(0x07, at(10, 23)), event(0x08, at(11, 7))])))
        var ledger = RingSleepMarkerLedger()
        ledger.merge(f, ring: "A", now: at(11, 8))
        let once = ledger
        ledger.merge(f, ring: "A", now: at(11, 9))
        XCTAssertEqual(ledger, once, "the ring re-sends its log on every drain")
    }

    func testOldAndFutureMarkersAreDroppedAndOtherRingsAge() throws {
        let now = at(25, 12)
        let f = try XCTUnwrap(RingEventLog.decodeFrame(frame([
            event(0x07, at(10, 23)),                 // 14.5 days old
            event(0x08, at(25, 14)),                 // 2 h in the future
            event(0x07, at(24, 23)), event(0x08, at(25, 7)),
        ])))
        var ledger = RingSleepMarkerLedger(events: ["B": [event(0x07, at(1, 23))]])
        ledger.merge(f, ring: "A", now: now)
        XCTAssertEqual(ledger.markers(ring: "A").map(\.date), [at(24, 23), at(25, 7)])
        XCTAssertNil(ledger.events["B"], "a retired ring's markers age out")
    }

    func testTheLedgerIsBoundedPerRing() throws {
        let now = at(25, 12)
        let many = (0..<300).map { event(0x07, now.addingTimeInterval(-Double($0) * 60)) }
        var ledger = RingSleepMarkerLedger()
        for chunk in stride(from: 0, to: many.count, by: 40) {
            let f = try XCTUnwrap(RingEventLog.decodeFrame(frame(Array(many[chunk..<min(chunk + 40, many.count)]))))
            ledger.merge(f, ring: "A", now: now)
        }
        XCTAssertEqual(ledger.markers(ring: "A").count, RingSleepMarkerLedger.maxPerRing)
        XCTAssertEqual(ledger.markers(ring: "A").last?.date, now, "the newest are kept")
    }

    func testAClockCorrectionMoveShiftsTheBankedMarkersSoTheNextFrameDoesNotDoubleThem() throws {
        var ledger = RingSleepMarkerLedger()
        let raw = [event(0x07, at(10, 23)), event(0x08, at(11, 7))]
        ledger.merge(try XCTUnwrap(RingEventLog.decodeFrame(frame(raw))), ring: "A", now: at(11, 8))
        ledger.shift(ring: "A", by: 4 * 3600)
        let corrected = raw.map { RingEvent(type: $0.type, value: $0.value,
                                            cursor: RingClockOffset.corrected($0.cursor, by: 4 * 3600)) }
        ledger.merge(try XCTUnwrap(RingEventLog.decodeFrame(frame(corrected))), ring: "A", now: at(11, 12))
        XCTAssertEqual(ledger.markers(ring: "A").count, 2)
        XCTAssertEqual(ledger.markers(ring: "A").map(\.date), [at(11, 3), at(11, 11)])
    }

    func testTheLedgerRoundTripsThroughUserDefaults() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "RingSleepMarkersTests"))
        defaults.removePersistentDomain(forName: "RingSleepMarkersTests")
        let ledger = RingSleepMarkerLedger(events: ["A": [event(0x07, at(10, 23))]])
        ledger.save(defaults)
        XCTAssertEqual(RingSleepMarkerLedger.load(defaults), ledger)
        defaults.removePersistentDomain(forName: "RingSleepMarkersTests")
    }

    // MARK: pairing

    func testPairsAStartWithTheNextWake() {
        let p = RingSleepMarkers.pairs([event(0x08, at(11, 7)), event(0x07, at(10, 23))])
        XCTAssertEqual(p, [RingSleepMarkers.Pair(start: at(10, 23), end: at(11, 7))])
    }

    func testAStartWithNoWakeAWakeWithNoStartAndATooLongGapStayUnpaired() {
        let p = RingSleepMarkers.pairs([
            event(0x07, at(10, 23)),          // closed by the next 07
            event(0x07, at(11, 23)),          // its 08 is 19 h later: too long
            event(0x08, at(12, 18)),
            event(0x08, at(13, 7)),           // no 07 before it
        ])
        XCTAssertEqual(p, [
            RingSleepMarkers.Pair(start: at(10, 23), end: nil),
            RingSleepMarkers.Pair(start: at(11, 23), end: nil),
            RingSleepMarkers.Pair(start: nil, end: at(12, 18)),
            RingSleepMarkers.Pair(start: nil, end: at(13, 7)),
        ])
    }

    // MARK: the diagnostics section

    func testTheSectionPrintsEachPairBesideItsStoredNightWithSignedMinutes() {
        let ledger = RingSleepMarkerLedger(events: ["A": [event(0x07, at(10, 23, 10)), event(0x08, at(11, 6, 50))]])
        let night = RingSleepMarkers.NightRef(start: at(10, 23), end: at(11, 7, 30))
        let s = RingSleepMarkers.diagnosticsSection(ledger: ledger, nights: [night], overflowHidden: [:], format: fmt)
        XCTAssertTrue(s[0].contains("UNCONFIRMED"))
        XCTAssertTrue(s.contains("  10 23:10 -> 11 06:50  stored 10 23:00 -> 11 07:30  start +10m, end -40m"), "\(s)")
        XCTAssertTrue(s.contains { $0.contains("summary: 1 wake marker(s)") && $0.contains("median |end| 40m") }, "\(s)")
    }

    func testAnEditedNightAlsoPrintsTheDeltaAgainstTheUsersOwnWindow() {
        let ledger = RingSleepMarkerLedger(events: ["A": [event(0x07, at(10, 23)), event(0x08, at(11, 8))]])
        let night = RingSleepMarkers.NightRef(start: at(10, 20), end: at(11, 5),
                                              editedStart: at(10, 23, 30), editedEnd: at(11, 8, 15))
        let s = RingSleepMarkers.diagnosticsSection(ledger: ledger, nights: [night], overflowHidden: [:], format: fmt)
        XCTAssertTrue(s.contains { $0.contains("vs edited 10 23:30 -> 11 08:15: start -30m end -15m") }, "\(s)")
    }

    func testAPairWithNoStoredNightAndAnEmptyLedgerSaySo() {
        let ledger = RingSleepMarkerLedger(events: ["A": [event(0x07, at(10, 23)), event(0x08, at(11, 7))]])
        let far = RingSleepMarkers.NightRef(start: at(20, 23), end: at(21, 7))
        let s = RingSleepMarkers.diagnosticsSection(ledger: ledger, nights: [far], overflowHidden: [:], format: fmt)
        XCTAssertTrue(s.contains("  10 23:00 -> 11 07:00  no stored night"), "\(s)")
        let empty = RingSleepMarkers.diagnosticsSection(ledger: .init(), nights: [], overflowHidden: [:], format: fmt)
        XCTAssertEqual(empty.last, "  (none seen)")
    }

    func testAnOverflowedLogIsFlaggedEvenWithNoMarkers() {
        let s = RingSleepMarkers.diagnosticsSection(ledger: .init(), nights: [], overflowHidden: ["A": 12], format: fmt)
        XCTAssertTrue(s.contains { $0.contains("OVERFLOWED (12 hidden)") }, "\(s)")
    }

    func testTheNightWithTheLargestOverlapIsChosen() {
        let pair = RingSleepMarkers.Pair(start: at(10, 23), end: at(11, 7))
        let nap = RingSleepMarkers.NightRef(start: at(10, 19), end: at(10, 20))
        let night = RingSleepMarkers.NightRef(start: at(10, 22), end: at(11, 7))
        XCTAssertEqual(RingSleepMarkers.matchingNight(pair, nights: [nap, night]), night)
    }
}
