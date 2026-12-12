import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// The wiring of the ring's overnight `07`/`08` event-log markers (`RingSleepMarkers`): banked from
/// every `0x50` frame, moved with a clock-correction change, printed in the diagnostics export, and
/// read by nothing else. `RingSession` can't be built in a test (#421), so the call sites are pinned
/// on comment-stripped source; the rules themselves are behaviour-tested in the Kit.
final class RingSleepMarkerWiringTests: XCTestCase {

    private static func source(_ file: String) throws -> String {
        PointerWalkTripwire.stripComments(
            try String(contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
    }

    func testEveryEventFrameBanksTheMarkersBeforeTheActivityLedger() throws {
        let src = try Self.source("BLE/RingSession.swift")
        let body = try XCTUnwrap(PointerWalkTripwire.body(of: "recordRingActivityEvents", in: src))
        let merge = try XCTUnwrap(body.range(of: "markers.merge(frame, ring: ring, now: Date())"))
        let save = try XCTUnwrap(body.range(of: "if markers != storedMarkers { markers.save() }"))
        let activity = try XCTUnwrap(body.range(of: "RingActivityEventLedger.load()"))
        XCTAssertLessThan(merge.lowerBound, save.lowerBound)
        XCTAssertLessThan(save.lowerBound, activity.lowerBound,
                          "banked before the activity ledger's early return on an unchanged ledger")
    }

    func testAClockCorrectionMoveShiftsTheMarkersWithTheActivityMarkers() throws {
        let src = try Self.source("BLE/RingSession.swift")
        XCTAssertEqual(src.components(separatedBy: "sleepMarkers.shift(ring: peripheral.identifier.uuidString, by: delta)").count - 1, 1)
        XCTAssertEqual(src.components(separatedBy: "sleepMarkers.save()").count - 1, 1)
    }

    func testTheDiagnosticsExportPrintsTheSection() throws {
        let src = try Self.source("Diagnostics/DiagnosticsReport.swift")
        XCTAssertEqual(src.components(separatedBy: "s.append(contentsOf: sleepMarkerSection(").count - 1, 1)
    }

    func testNothingElseInTheAppReadsTheMarkers() throws {
        let fm = FileManager.default
        let files = PointerWalkTripwire.scannedRoots.flatMap { root in
            (fm.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
                .filter { $0.pathExtension == "swift" }
        }
        XCTAssertFalse(files.isEmpty)
        var hits: [String] = []
        for f in files {
            let text = PointerWalkTripwire.stripComments(try String(contentsOf: f, encoding: .utf8))
            let n = text.components(separatedBy: "RingSleepMarker").count - 1
            if n > 0 { hits.append("\(f.lastPathComponent)×\(n)") }
        }
        XCTAssertEqual(hits.sorted(), ["DiagnosticsReport.swift×3", "RingSession.swift×2"],
                       "the markers are diagnostics only: no gate, sync, alert or Health write reads them")
    }
}
