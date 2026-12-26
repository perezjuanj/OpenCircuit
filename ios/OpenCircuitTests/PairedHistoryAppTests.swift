import Foundation
import OpenCircuitKit
import SQLite3
import XCTest
@testable import OpenCircuit

final class PairedHistoryAppTests: XCTestCase {
    private let tick = Date(timeIntervalSinceReferenceDate: 7)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var ringA: PairedHistoryStore { store("ring-a") }
    private var file: URL { root.appendingPathComponent("ring-a.sqlite3") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func store(_ ring: String, checkpoint: @escaping (PairedHistoryStore.Checkpoint) throws -> Void = { _ in })
        -> PairedHistoryStore {
        PairedHistoryStore(namespace: ring, directory: root, checkpoint: checkpoint)
    }

    private func frame(state: UInt8 = 0xa5) -> [UInt8] {
        let body: [UInt8] = [0x47, 0x5a, 0xf7, 0x0d, 0, 0, 1, state, 0xff]
            + Array(repeating: 0, count: 41)
        return body + [Frame.xorTrailer(body)]
    }

    private func seed() throws -> PairedHistoryStore.Receipt {
        try ringA.archive(frame(), receivedAt: tick, context: .init())
    }

    @MainActor
    func testFrameHandlerACKsBeforeArchivingAndCountsEveryArrival() throws {
        let wire = frame()
        let context = PairedHistoryStore.Context()
        var trace: HistoryChannelTrace? = .init(label: "sleep", channel: 0)
        var acks: [[UInt8]] = []
        for id in Int64(1)...2 {
            trace?.note(frame: wire)   // the frame handler counts the arrival from the wire
            RingSession.handlePairedHistoryPage(wire, receivedAt: tick, context: context,
                                                store: ringA, trace: &trace) { ack in
                acks.append(ack)
                XCTAssertNil(try? self.ringA.receipt(id))
            }
            let stored = try XCTUnwrap(ringA.receipt(id))
            XCTAssertEqual(stored.id, id)
            XCTAssertEqual(stored.receivedAt, tick)
            XCTAssertEqual(stored.page, .init(wire: Data(wire), context: context, disposition: .supported))
            XCTAssertEqual(stored.pageID, 1)
        }
        XCTAssertEqual(acks, [Command.pageAck47, Command.pageAck47])
        XCTAssertEqual(trace?.page47Count, 2)
        XCTAssertEqual(trace?.page47ArchiveFailureCount, 0)
        XCTAssertNil(try ringA.receipt(3))
    }

    func testOtherRingAndDifferentWireAndSourceContextsStayDistinct() throws {
        let context = PairedHistoryStore.Context()
        let alternatives: [([UInt8], PairedHistoryStore.Context)] = [
            (frame(), context),
            (frame(), .init(sourceProfile: "invented-profile-a")),
            (frame(), .init(correctionSeconds: 17)),
            (frame(), .init(firmware: "invented-fw", generation: "invented-generation", openChannel: 3)),
            (frame(state: 0xa4), context),
        ]
        let ringB = store("ring-b")
        try ringB.archive(frame(), receivedAt: tick, context: context)
        var pageIDs = Set<Int64>()
        for (index, alternative) in alternatives.enumerated() {
            let (wire, context) = alternative
            try ringA.archive(wire, receivedAt: tick, context: context)
            let receipt = try XCTUnwrap(ringA.receipt(Int64(index + 1)))
            XCTAssertTrue(pageIDs.insert(receipt.pageID).inserted)
            XCTAssertEqual(receipt.page.wire, Data(wire))
            XCTAssertEqual(receipt.page.context, context)
        }
        XCTAssertEqual(try ringB.receipt(1)?.page.wire, Data(frame()))
        XCTAssertNil(try ringB.receipt(2))
    }

    @MainActor
    func testFrameHandlerACKsAndArchivesQuarantinedPages() throws {
        let original = try seed()
        var corrupt = frame()
        corrupt[corrupt.count - 1] ^= 1
        let empty: [UInt8] = [0x47, 0, 0, 0x47]
        let context = PairedHistoryStore.Context(layout: .unrecognized, sourceProfile: "invented-profile-a")
        let cases: [([UInt8], PairedHistoryStore.Context, PairedHistory.QuarantineReason)] = [
            (corrupt, .init(), .invalidChecksum),
            (empty, .init(), .unsupportedGeometry),
            (frame(), context, .unknownLayout),
        ]
        var trace: HistoryChannelTrace? = .init(label: "sleep", channel: 0)
        var acks: [[UInt8]] = []
        for (index, entry) in cases.enumerated() {
            let (wire, context, reason) = entry
            trace?.note(frame: wire)
            RingSession.handlePairedHistoryPage(wire, receivedAt: tick, context: context,
                                                store: ringA, trace: &trace) { acks.append($0) }
            XCTAssertEqual(try ringA.receipt(Int64(index + 2))?.page,
                           .init(wire: Data(wire), context: context, disposition: .quarantined(reason)))
        }
        XCTAssertEqual(acks, Array(repeating: Command.pageAck47, count: cases.count))
        XCTAssertEqual(trace?.page47Count, cases.count)
        XCTAssertEqual(trace?.page47ArchiveFailureCount, 0)
        XCTAssertEqual(try ringA.receipt(1), original)
    }

    func testLegacyCorrectionDoesNotChangeArchivedCountersOrInferGenerationTime() throws {
        var wire = frame()
        wire[1] = 0
        wire[3] = 0x0c
        wire[wire.count - 1] = Frame.xorTrailer(wire.dropLast())
        let corrected = RingClockOffset.correctedFrame(wire, by: 17)
        let rawLegacy = try XCTUnwrap(EpochRecord.parsePPGPage(Data(wire)).first)
        let correctedLegacy = try XCTUnwrap(EpochRecord.parsePPGPage(Data(corrected)).first)
        XCTAssertEqual(correctedLegacy.timestamp.timeIntervalSince(rawLegacy.timestamp), 17)

        let context = PairedHistoryStore.Context(correctionSeconds: 17)
        try ringA.archive(wire, receivedAt: tick, context: context)
        let stored = try XCTUnwrap(ringA.receipt(1)).page
        XCTAssertEqual(stored.wire, Data(wire))
        XCTAssertNotEqual(stored.wire, Data(corrected))
        XCTAssertEqual(stored.context.correctionSeconds, 17)
        XCTAssertNil(stored.context.sourceProfile)
        guard case .supported(let records) = PairedHistory.decode(Array(stored.wire), layout: stored.context.layout) else {
            return XCTFail("Expected the stored raw page to decode")
        }
        XCTAssertEqual(records.first?.counterLow24, 1)
        XCTAssertNil(records.first?.generationTime)
    }

    @MainActor
    func testFrameHandlerKeepsCountingArrivalsWhenArchiveFails() throws {
        try Data([1, 2, 3, 4]).write(to: file)
        var trace: HistoryChannelTrace? = .init(label: "sleep", channel: 0)
        var acks: [[UInt8]] = []
        for _ in 0..<5 {
            trace?.note(frame: frame())
            RingSession.handlePairedHistoryPage(frame(), receivedAt: tick, context: .init(),
                                                store: ringA, trace: &trace) { acks.append($0) }
        }

        XCTAssertEqual(acks, Array(repeating: Command.pageAck47, count: 5))
        XCTAssertEqual(trace?.page47Count, 5)
        XCTAssertEqual(trace?.page47ArchiveFailureCount, 5)
        XCTAssertEqual(trace?.outcome, .ppgOnly)
    }

    /// The static handler's ACK is only real if the delegate hands it the real writer. A no-op
    /// closure here would send no `c7 00 00` at all, stall the ring before its `0x4c` sleep pages,
    /// and pass every test above, so pin the 0x47 branch's call site itself.
    func testTheRingSessionPageBranchPassesTheRealWriterToTheHandler() throws {
        let source = PointerWalkTripwire.stripComments(try String(
            contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent("BLE/RingSession.swift"), encoding: .utf8))
        let lines = source.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let calls = lines.indices.filter { lines[$0].hasPrefix("Self.handlePairedHistoryPage(wire,") }
        XCTAssertEqual(calls.count, 1, "one 0x47 call site")
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(lines[call + 1], "store: store, trace: &self.activeDrainTrace) { self.write($0) }",
                       "the 0x47 page is ACKed through the session's real writer")
        let handler = try XCTUnwrap(PointerWalkTripwire.body(of: "handlePairedHistoryPage", in: source))
        let firstStatement = handler.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("static func") && !$0.hasPrefix("context:") && !$0.hasPrefix("trace:") && $0 != "{" }
        XCTAssertEqual(firstStatement, "write(Command.pageAck47)", "the ACK is the handler's first statement")
    }

    /// Forget-ring and the store reset delete the archives through the helpers tested above; pin
    /// that both call sites still call them.
    func testForgetRingAndStoreResetCallTheArchiveDeletion() throws {
        func body(_ file: String, _ function: String) throws -> String {
            let source = PointerWalkTripwire.stripComments(try String(
                contentsOf: PointerWalkTripwire.appRoot.appendingPathComponent(file), encoding: .utf8))
            return try XCTUnwrap(PointerWalkTripwire.body(of: function, in: source), function)
        }
        XCTAssertTrue(try body("BLE/RingScanner.swift", "forgetActiveRing")
            .contains("try PairedHistoryStore(namespace: ringID).removeArchive()"))
        XCTAssertTrue(try body("App.swift", "wipeAndRecoverForeground")
            .contains("try PairedHistoryStore.removeAll(in: config.url.deletingLastPathComponent())"))
    }

    func testRetentionPrunesOldReceiptsAndOnlyUnreferencedPages() throws {
        let old = try seed()
        let retainedWire = frame(state: 0xa4)
        let retained = try ringA.archive(retainedWire, receivedAt: tick, context: .init())
        try sql("""
            WITH RECURSIVE ids(id) AS (
                SELECT 3 UNION ALL SELECT id + 1 FROM ids WHERE id < \(PairedHistoryStore.receiptLimit)
            )
            INSERT INTO receipts(id, page_id, received_at)
            SELECT id, \(retained.pageID), 7 FROM ids;
            """)

        let newest = try ringA.archive(retainedWire, receivedAt: tick, context: .init())
        XCTAssertNil(try ringA.receipt(old.id))
        XCTAssertNil(try ringA.receipt(retained.id))
        XCTAssertEqual(try ringA.receipt(Int64(PairedHistoryStore.receiptLimit))?.page, retained.page)
        XCTAssertEqual(try ringA.receipt(newest.id), newest)
        XCTAssertEqual(newest.pageID, retained.pageID)
        XCTAssertNotEqual(try seed().pageID, old.pageID)
    }

    func testForgetRemovesOnlyTheRingArchiveAndEraseRemovesAllArchives() throws {
        let support = root.appendingPathComponent("support", isDirectory: true)
        let directory = support.appendingPathComponent("PairedHistory", isDirectory: true)
        let first = PairedHistoryStore(namespace: "ring-a", directory: directory)
        let second = PairedHistoryStore(namespace: "ring-b", directory: directory)
        try first.archive(frame(), receivedAt: tick, context: .init())
        let otherReceipt = try second.archive(frame(), receivedAt: tick, context: .init())
        let firstFile = directory.appendingPathComponent("ring-a.sqlite3")
        let journal = directory.appendingPathComponent("ring-a.sqlite3-journal")
        try Data().write(to: journal)

        try first.removeArchive()
        try first.removeArchive()
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertEqual(try second.receipt(otherReceipt.id), otherReceipt)

        try PairedHistoryStore.removeAll(in: support)
        try PairedHistoryStore.removeAll(in: support)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: support.path))
    }

    func testRejectsMissingNamespaceAndDoesNotTreatUnreadableFileAsEmpty() throws {
        XCTAssertThrowsError(try store("").archive(frame(), receivedAt: tick, context: .init())) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .archiveLocation)
        }
        let unreadable = Data([1, 2, 3, 4])
        try unreadable.write(to: file)
        XCTAssertThrowsError(try ringA.archive(frame(), receivedAt: tick, context: .init()))
        XCTAssertEqual(try Data(contentsOf: file), unreadable)
    }

    func testInvalidSchemaVersionPreservesExistingFile() throws {
        _ = try seed()
        try sql("PRAGMA user_version = 99")
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try ringA.archive(frame(), receivedAt: tick, context: .init())) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .schema)
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testRingMismatchNeverReassignsArchivedReceipts() throws {
        let original = try seed()
        let wrongFile = root.appendingPathComponent("ring-b.sqlite3")
        try FileManager.default.copyItem(at: file, to: wrongFile)
        let before = try Data(contentsOf: wrongFile)
        XCTAssertThrowsError(try store("ring-b").archive(frame(), receivedAt: tick, context: .init())) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .ringMismatch)
        }
        XCTAssertEqual(try Data(contentsOf: wrongFile), before)
        XCTAssertEqual(try ringA.receipt(1), original)
    }

    func testAppendAndWriteFailuresDoNotLeavePartialHistory() throws {
        let original = try seed()
        for point in [PairedHistoryStore.Checkpoint.append, .write] {
            let failing = store("ring-a") { if $0 == point { throw TestError.injected } }
            XCTAssertThrowsError(try failing.archive(frame(state: 0xa4), receivedAt: tick, context: .init()))
            XCTAssertEqual(try ringA.receipt(1), original)
            XCTAssertNil(try ringA.receipt(2))
        }
        try sql("CREATE TRIGGER fail_write BEFORE INSERT ON receipts BEGIN SELECT RAISE(ABORT, 'test'); END;")
        XCTAssertThrowsError(try ringA.archive(frame(state: 0xa4), receivedAt: tick, context: .init()))
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertNil(try ringA.receipt(2))
        try sql("DROP TRIGGER fail_write")
        try ringA.archive(frame(state: 0xa4), receivedAt: tick, context: .init())
        XCTAssertEqual(try ringA.receipt(2)?.pageID, 2, "failed transactions did not leave extra page blobs")
    }

    func testFailedInitialAppendCanRetryWithoutReplacingAnyArchive() throws {
        let failing = store("ring-a") { if $0 == .append { throw TestError.injected } }
        XCTAssertThrowsError(try failing.archive(frame(), receivedAt: tick, context: .init()))
        XCTAssertNil(try ringA.receipt(1))
        XCTAssertEqual(try seed().pageID, 1)
    }

    func testRealCommitFailureRollsBack() throws {
        let original = try seed()
        let reader = try openDatabase(flags: SQLITE_OPEN_READONLY)
        let failing = store("ring-a") { point in
            if point == .synchronize {
                // In rollback-journal mode, a reader holding a shared lock blocks the writer's commit.
                try self.exec("BEGIN; SELECT id FROM receipts;", in: reader)
            }
        }
        defer { sqlite3_close(reader) }
        XCTAssertThrowsError(try failing.archive(frame(state: 0xa4), receivedAt: tick, context: .init())) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .sqlite(SQLITE_BUSY))
        }
        try exec("ROLLBACK", in: reader)
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertNil(try ringA.receipt(2))
    }

    func testReadbackMustMatchReceiptToTheExactPage() throws {
        let original = try seed()
        let failing = store("ring-a") { point in
            if point == .readback { try self.sql("UPDATE receipts SET page_id = 1 WHERE id = 2") }
        }
        XCTAssertThrowsError(try failing.archive(frame(state: 0xa4), receivedAt: tick, context: .init())) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .readbackMismatch)
        }
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertEqual(try ringA.receipt(2)?.pageID, 1, "the fault changed the actual on-disk association")
    }

    func testReadbackErrorLeavesCommittedReceipt() throws {
        let original = try seed()
        let failing = store("ring-a") { if $0 == .readback { throw TestError.injected } }
        XCTAssertThrowsError(try failing.archive(frame(state: 0xa4), receivedAt: tick, context: .init()))
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertEqual(try ringA.receipt(2)?.page.wire, Data(frame(state: 0xa4)))
    }

    private func openDatabase(flags: Int32) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, flags, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            throw TestError.sqlite
        }
        return try XCTUnwrap(db)
    }

    private func sql(_ sql: String) throws {
        let db = try openDatabase(flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(db) }
        try exec(sql, in: db)
    }

    private func exec(_ sql: String, in db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw TestError.sqlite }
    }

    private enum TestError: Error { case injected, sqlite }
}
