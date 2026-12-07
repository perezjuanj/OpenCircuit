import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// The shared hypnogram's pure helpers: which segment a touch reads out, and where the step lines go.
// Every time is synthetic.

@MainActor
final class SleepHypnogramChartTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    private func seg(_ from: Double, _ to: Double, _ stage: SleepStage) -> SleepSegment {
        SleepSegment(start: at(from), end: at(to), stage: stage)
    }

    func testPlottedDropsInBedAndEmptySegmentsAndSortsByTime() {
        let plotted = SleepHypnogramChart.plotted([
            seg(30, 60, .asleepDeep), seg(0, 90, .inBed), seg(0, 30, .asleepCore), seg(60, 60, .awake),
        ])
        XCTAssertEqual(plotted.map(\.stage), [.asleepCore, .asleepDeep])
    }

    func testMissingRingEpochMarksAnUnchangedStageTimeline() throws {
        let first: UInt32 = 220_526_400
        let complete = try (0..<160).map { index -> BulkRecord in
            let counter = first + UInt32(index * BulkRecord.epochSeconds)
            var raw = [UInt8](repeating: 0, count: BulkRecord.length)
            withUnsafeBytes(of: counter.bigEndian) { raw.replaceSubrange(0..<4, with: $0) }
            let awake = index < 8 || index >= 152
            raw[4] = awake ? 0 : 52
            raw[8] = awake ? 0x12 : 0x62
            raw.replaceSubrange(10..<15, with: [UInt8](repeating: awake ? 20 : 1, count: 5))
            return try XCTUnwrap(BulkRecord(raw))
        }
        var incomplete = complete
        let omitted = incomplete.remove(at: 80).date()
        let missing = omitted ..< omitted.addingTimeInterval(TimeInterval(BulkRecord.epochSeconds))
        let stage: ([BulkRecord]) -> [SleepSegment] = {
            SleepStaging.classifyRingNight(from: $0, wearTemperatures: [], baseline: nil)
        }
        let segments = stage(complete)
        XCTAssertEqual(stage(incomplete), segments)
        let plotted = SleepHypnogramChart.plotted(segments)
        XCTAssertNotNil(SleepHypnogramChart.segment(at: omitted, in: plotted))
        let window = try XCTUnwrap(segments.map(\.start).min()) ..< XCTUnwrap(segments.map(\.end).max())

        for (records, expected) in [(complete, []), (incomplete, [missing])] {
            let evidence = try XCTUnwrap(SleepEpochCoverage(records: records, in: window))
            let data = SleepHypnogramCodec.encode(segments, epochCoverage: evidence)
            let visible = SleepHypnogramChart.visibleCoverage(SleepHypnogramCodec.decodeEpochCoverage(data), in: plotted)
            XCTAssertEqual(visible.gaps, expected)
            XCTAssertFalse(visible.hasUnknown)
        }

        let legacy = SleepHypnogramCodec.encode(segments)
        let unknown = SleepHypnogramChart.visibleCoverage(SleepHypnogramCodec.decodeEpochCoverage(legacy), in: plotted)
        XCTAssertTrue(unknown.gaps.isEmpty)
        XCTAssertFalse(unknown.hasUnknown, "a night saved before coverage existed must not get a note")

        // Coverage that stops short of the timeline on screen (an edit extended the night) does.
        let evidence = try XCTUnwrap(SleepEpochCoverage(records: complete, in: window))
        let extended = segments + [SleepSegment(start: window.upperBound,
                                                end: window.upperBound.addingTimeInterval(1800), stage: .awake)]
        let partial = SleepHypnogramChart.visibleCoverage(evidence, in: SleepHypnogramChart.plotted(extended))
        XCTAssertTrue(partial.gaps.isEmpty)
        XCTAssertTrue(partial.hasUnknown)
    }

    /// The coverage a ring night is saved with (`RingSession.epochCoverage`) is judged on the whole drained
    /// archive: an epoch the night scoper left out was still received, so it is not a missing sample.
    func testSavedCoverageIsJudgedOnTheArchiveNotOnlyTheNightsOwnRecords() throws {
        let first: UInt32 = 220_526_400
        let archive = try (0..<160).map { index -> BulkRecord in
            var raw = [UInt8](repeating: 0, count: BulkRecord.length)
            let counter = first + UInt32(index * BulkRecord.epochSeconds)
            withUnsafeBytes(of: counter.bigEndian) { raw.replaceSubrange(0..<4, with: $0) }
            raw[4] = 52
            raw[8] = 0x62
            return try XCTUnwrap(BulkRecord(raw))
        }
        let start = archive[0].date(), end = archive[159].date()
        let staged = [SleepSegment(start: start, end: end, stage: .asleepCore)]

        var scoped = archive
        scoped.remove(at: 80)   // e.g. an epoch the night scoper dropped
        let fromArchive = try XCTUnwrap(RingSession.epochCoverage(of: staged, archive: archive))
        XCTAssertEqual(fromArchive.gaps, [], "a received epoch counted as missing")
        XCTAssertEqual(try XCTUnwrap(RingSession.epochCoverage(of: staged, archive: scoped)).gaps.count, 1,
                       "control: the same epoch missing from the archive is a gap")
        XCTAssertNil(RingSession.epochCoverage(of: [], archive: archive))
        XCTAssertNil(RingSession.epochCoverage(of: [SleepSegment(start: start, end: start, stage: .asleepCore)],
                                               archive: archive))
    }

    /// The ring's night-persist path is the only producer of saved coverage, and nothing else exercises
    /// it: pin that every persist hands it the archive union and that the coverage rides in the same
    /// `saveSleepSummary` extras as the timeline.
    func testTheRingPersistPathSavesCoverageFromTheArchiveUnion() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit/BLE/RingSession.swift")
        let code = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        func count(_ needle: String) -> Int { code.components(separatedBy: needle).count - 1 }
        let calls = count("persistSleepAndSteps(nightRecords:") - count("func persistSleepAndSteps(nightRecords:")
        XCTAssertGreaterThan(calls, 0)
        XCTAssertEqual(count("persistSleepAndSteps(nightRecords: nightRecords, archive: union)"), calls,
                       "a night persist that doesn't pass the archive union")
        XCTAssertEqual(count("stagedEpochCoverage = Self.epochCoverage(of: stagedSegments, archive: archive)"), 1)
        XCTAssertEqual(count("extras.epochCoverage = stagedEpochCoverage"), 1)
    }

    func testATouchReadsTheSegmentUnderItAndABoundaryBelongsToTheNextOne() {
        let plotted = SleepHypnogramChart.plotted([seg(0, 30, .asleepCore), seg(30, 50, .asleepREM)])
        XCTAssertEqual(SleepHypnogramChart.segment(at: at(10), in: plotted)?.stage, .asleepCore)
        XCTAssertEqual(SleepHypnogramChart.segment(at: at(30), in: plotted)?.stage, .asleepREM)
        XCTAssertNil(SleepHypnogramChart.segment(at: at(50), in: plotted), "past the night: nothing")
        XCTAssertNil(SleepHypnogramChart.segment(at: at(-1), in: plotted), "before the night: nothing")
    }

    func testStepLinesJoinOnlyTouchingSegmentsOfDifferentStages() {
        let plotted = SleepHypnogramChart.plotted([
            seg(0, 30, .asleepCore), seg(30, 40, .asleepCore),   // same stage: no line
            seg(42, 60, .asleepDeep),                             // 2 min apart: joined
            seg(120, 150, .awake),                                // an hour apart: not joined
        ])
        let steps = SleepHypnogramChart.transitions(plotted)
        XCTAssertEqual(steps.count, 1)
        XCTAssertEqual(steps.first?.time, at(42))
        XCTAssertEqual(steps.first?.from, .light)
        XCTAssertEqual(steps.first?.to, .deep)
    }

    func testTheReadoutSpanGivesHoursOnlyPastAnHour() {
        XCTAssertTrue(SleepHypnogramChart.span(seg(0, 37, .asleepREM)).hasSuffix("· 37m"))
        XCTAssertTrue(SleepHypnogramChart.span(seg(0, 95, .asleepCore)).hasSuffix("· 1h 35m"))
    }

    func testATapPicksABlockATapOnItAgainOrOnNothingClears() {
        let plotted = SleepHypnogramChart.plotted([seg(0, 30, .asleepCore), seg(30, 50, .asleepREM)])
        let first = SleepHypnogramChart.nextSelection(tapped: at(10), current: nil, in: plotted)
        XCTAssertEqual(first, at(10), "a tap on a block picks it")
        XCTAssertEqual(SleepHypnogramChart.nextSelection(tapped: at(40), current: first, in: plotted), at(40),
                       "a tap on another block moves the pick")
        XCTAssertNil(SleepHypnogramChart.nextSelection(tapped: at(20), current: first, in: plotted),
                     "a second tap on the same block clears it")
        XCTAssertNil(SleepHypnogramChart.nextSelection(tapped: at(90), current: first, in: plotted),
                     "a tap off every block clears it")
    }
}
