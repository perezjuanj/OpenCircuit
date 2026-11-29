import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397, decision 99d: machine text never goes through a string catalog, so it stays English on a
/// phone set to any language once step 2 ships translations. Each production path runs with every
/// catalog lookup marked (`CatalogLookupMarker`); none of its output may carry a mark.
final class MachineTextNotLocalizedTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_772_714_096)

    /// The marker really sees catalog lookups on this host; otherwise the checks below prove nothing.
    func testTheMarkerSeesCatalogCopy() {
        CatalogLookupMarker.run {
            XCTAssertTrue(CatalogLookupMarker.isMarked(TodayScoresCopy.tier(.good)))
            XCTAssertTrue(CatalogLookupMarker.isMarked(PluralCopy.minutes(2)))
            XCTAssertTrue(CatalogLookupMarker.isMarked(StrainLevelProbe.kitCopy()))
        }
        XCTAssertEqual(TodayScoresCopy.tier(.good), "Good")
    }

    /// RingSession's drain summary: raw capture log and the sync-outcome detail.
    func testTheDrainSummaryIsNotLocalized() {
        let out = CatalogLookupMarker.run {
            [RingSession.drainSummary(["sleep": 12, "all-day": 3400, "sport": 7], includesSport: true),
             RingSession.drainSummary(["sleep": 0], includesSport: false)]
        }
        XCTAssertEqual(out, ["sleep 12 · all-day 3400 epochs · sport 7 samples", "sleep 0 · all-day 0 epochs"])
        XCTAssertFalse(out.contains(where: CatalogLookupMarker.isMarked))
    }

    /// The activity log's share file, every record kind included.
    func testTheActivityLogExportIsNotLocalized() {
        let kinds: [TaskRecord.Kind] = [.appRefresh, .processing, .foreground, .cbWake, .sleepFocus, .backgroundSync]
        let records = kinds.enumerated().map {
            TaskRecord(date: t0.addingTimeInterval(Double($0.offset) * 60), kind: $0.element, success: $0.offset % 2 == 0,
                       detail: $0.offset == 0 ? RingSession.drainSummary(["sleep": 1], includesSport: false) : nil)
        }
        let metrics = [MetricRecord(date: t0, source: "hr", detail: "stored=3")]
        let utc = TimeZone(identifier: "UTC")!
        let lines = CatalogLookupMarker.run {
            ActivityLogExport.machineLines(periodLabel: "7d", records: records, metricRecords: metrics, now: t0, timeZone: utc)
        }
        XCTAssertFalse(lines.contains(where: CatalogLookupMarker.isMarked), lines.joined(separator: "\n"))
        XCTAssertEqual(lines[0], "=== OpenCircuit activity log (7d) ===")
        XCTAssertEqual(lines[1], "Exported: 2026-03-05 12:34")
        XCTAssertTrue(lines.contains("✓ [2026-03-05 12:34] App refresh — sleep 1 · all-day 0 epochs"), lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains("✗ [2026-03-05 12:39] Background sync"))
        XCTAssertTrue(lines.contains("[2026-03-05 12:34] hr: stored=3"))
    }

    /// SleepProvenanceBreakdown's reason, written for the export and the diagnostics bundle.
    func testTheWithheldReasonIsNotLocalized() throws {
        let segs = [SleepSegment(start: t0, end: t0.addingTimeInterval(400 * 60), stage: .inBed, provenance: .asserted),
                    SleepSegment(start: t0, end: t0.addingTimeInterval(400 * 60), stage: .asleepCore, provenance: .asserted)]
        let reason = try CatalogLookupMarker.run { try XCTUnwrap(SleepProvenanceBreakdown(segments: segs).withheldReason) }
        XCTAssertFalse(CatalogLookupMarker.isMarked(reason), reason)
        XCTAssertEqual(reason, "400 min of this night's 400 min in-bed window holds no ring data")
    }
}

/// A Kit string that IS localized, to show Kit (`Bundle.module`) lookups are marked too.
private enum StrainLevelProbe {
    static func kitCopy() -> String { SleepConfidence.approximateDuration(120) }
}
