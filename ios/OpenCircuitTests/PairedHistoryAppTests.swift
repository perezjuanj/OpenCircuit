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
        XCTAssertEqual(try ringA.receive(frame(), receivedAt: tick, context: .init()) { _ in true },
                       .retained(ackSubmitted: true))
        return try XCTUnwrap(ringA.receipt(1))
    }

    func testACKObserverReopensExactReceiptAndDuplicateReceiptsRemainOrdered() throws {
        let wire = frame()
        let context = PairedHistoryStore.Context()
        var acks = 0
        for id in Int64(1)...2 {
            let result = try ringA.receive(wire, receivedAt: tick, context: context) { ack in
                acks += 1
                XCTAssertEqual(ack, Command.pageAck47)
                let stored = try? self.ringA.receipt(id)
                XCTAssertEqual(stored?.id, id)
                XCTAssertEqual(stored?.receivedAt, self.tick)
                XCTAssertEqual(stored?.page, .init(wire: Data(wire), context: context, disposition: .supported))
                XCTAssertEqual(stored?.pageID, 1)
                return true
            }
            XCTAssertTrue(result.ackSubmitted)
        }
        XCTAssertEqual(acks, 2)
        XCTAssertNotEqual(try ringA.receipt(1)?.id, try ringA.receipt(2)?.id)
        XCTAssertEqual(try ringA.receipt(1)?.pageID, try ringA.receipt(2)?.pageID)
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
        XCTAssertEqual(try ringB.receive(frame(), receivedAt: tick, context: context) { _ in true },
                       .retained(ackSubmitted: true))
        var pageIDs = Set<Int64>()
        for (index, alternative) in alternatives.enumerated() {
            let (wire, context) = alternative
            XCTAssertEqual(try ringA.receive(wire, receivedAt: tick, context: context) { _ in true },
                           .retained(ackSubmitted: true))
            let receipt = try XCTUnwrap(ringA.receipt(Int64(index + 1)))
            XCTAssertTrue(pageIDs.insert(receipt.pageID).inserted)
            XCTAssertEqual(receipt.page.wire, Data(wire))
            XCTAssertEqual(receipt.page.context, context)
        }
        XCTAssertEqual(try ringB.receipt(1)?.page.wire, Data(frame()))
        XCTAssertNil(try ringB.receipt(2))
    }

    func testACKFalseRetainsAndDoesNotCreditProgress() throws {
        var calls = 0
        let result = try ringA.receive(frame(), receivedAt: tick, context: .init()) { _ in
            calls += 1
            let retained = try? self.ringA.receipt(1)
            XCTAssertEqual(retained?.page.wire, Data(self.frame()))
            return false
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result, .retained(ackSubmitted: false))
        XCTAssertFalse(result.ackSubmitted)
        XCTAssertEqual(try ringA.receipt(1)?.page.wire, Data(frame()))
    }

    func testQuarantinePersistsWithContextAndNeverSubmitsACK() throws {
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
        for (index, entry) in cases.enumerated() {
            let (wire, context, reason) = entry
            let result = try ringA.receive(wire, receivedAt: tick, context: context, submitACK: unexpectedACK)
            XCTAssertEqual(result, .quarantined(reason))
            XCTAssertFalse(result.ackSubmitted)
            XCTAssertEqual(try ringA.receipt(Int64(index + 2))?.page,
                           .init(wire: Data(wire), context: context, disposition: .quarantined(reason)))
        }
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
        XCTAssertEqual(try ringA.receive(wire, receivedAt: tick, context: context) { _ in true },
                       .retained(ackSubmitted: true))
        let stored = try XCTUnwrap(ringA.receipt(1)).page
        XCTAssertEqual(stored.wire, Data(wire))
        XCTAssertNotEqual(stored.wire, Data(corrected))
        XCTAssertEqual(stored.context.correctionSeconds, 17)
        XCTAssertNil(stored.context.sourceProfile)
        guard case .supported(let records) = PairedHistory.decode(Array(stored.wire), layout: stored.context.layout) else {
            return XCTFail("Expected the stored raw page to decode")
        }
        XCTAssertEqual(records.first?.counter, 0x0c000001)
        XCTAssertNil(records.first?.generationTime)
    }

    func testNotificationRouteGatesOnlyPairedProgressAndPreservesLegacyBranches() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: ios.appendingPathComponent("OpenCircuit/BLE/RingSession.swift"), encoding: .utf8)
        let notify = try XCTUnwrap(source.components(separatedBy: "didUpdateValueFor characteristic: CBCharacteristic").last)
        let paired = try XCTUnwrap(notify.range(of: "case 0x47:")?.upperBound)
        let activity = try XCTUnwrap(notify.range(of: "case 0x4C:", range: paired..<notify.endIndex)?.lowerBound)
        let branch = notify[paired..<activity]
        XCTAssertTrue(branch.contains("self.pairedHistoryStore.receive(wire, receivedAt: receivedAt,"))
        XCTAssertTrue(branch.contains("context: context, submitACK: self.write"))
        XCTAssertTrue(source.contains("PairedHistoryStore(namespace: peripheral.identifier.uuidString)"))
        let submitGate = try XCTUnwrap(branch.range(of: "if reception.ackSubmitted {"))
        let quarantine = try XCTUnwrap(branch.range(of: "} else if case .quarantined"))
        XCTAssertEqual(source.components(separatedBy: "page47Count += 1").count, 2)
        for progress in ["drainSawPage = true", "syncQuietTicks = 0", "activeDrainPageCount += 1", "page47Count += 1"] {
            XCTAssertTrue(branch[submitGate.upperBound..<quarantine.lowerBound].contains(progress), progress)
            XCTAssertEqual(branch.components(separatedBy: progress).count, 2)
        }
        XCTAssertFalse(notify.contains("write(Command.pageAck47)"))
        XCTAssertTrue(branch.contains("self.handlePPGPage(data)"))
        XCTAssertTrue(branch.contains("self.logPPGTrend(bytes)"))
        XCTAssertTrue(source.contains("private let epochDecodingEnabled = false"))
        XCTAssertTrue(notify.contains("self.handleEndOfHistory(data)"))
        XCTAssertTrue(notify.contains("self.recordRingActivityEvents(bytes)"))
        let osa = try XCTUnwrap(notify.range(of: "case 0x48:")?.upperBound)
        let osaEnd = try XCTUnwrap(notify.range(of: "default: break", range: osa..<notify.endIndex)?.lowerBound)
        XCTAssertTrue(notify[osa..<osaEnd].contains("self.osaFrames.append(bytes)"))
        XCTAssertFalse(notify[osa..<osaEnd].contains("write("))
    }

    func testRejectsMissingNamespaceAndDoesNotTreatUnreadableFileAsEmpty() throws {
        XCTAssertThrowsError(try store("").receive(frame(), receivedAt: tick, context: .init(), submitACK: unexpectedACK)) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .archiveLocation)
        }
        let unreadable = Data([1, 2, 3, 4])
        try unreadable.write(to: file)
        XCTAssertThrowsError(try ringA.receive(frame(), receivedAt: tick, context: .init(), submitACK: unexpectedACK))
        XCTAssertEqual(try Data(contentsOf: file), unreadable)
    }

    func testInvalidSchemaVersionPreservesExistingFile() throws {
        _ = try seed()
        try sql("PRAGMA user_version = 99")
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try ringA.receive(frame(), receivedAt: tick, context: .init(), submitACK: unexpectedACK)) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .schema)
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testRingMismatchNeverReassignsArchivedReceipts() throws {
        let original = try seed()
        let wrongFile = root.appendingPathComponent("ring-b.sqlite3")
        try FileManager.default.copyItem(at: file, to: wrongFile)
        let before = try Data(contentsOf: wrongFile)
        XCTAssertThrowsError(try store("ring-b").receive(frame(), receivedAt: tick, context: .init(), submitACK: unexpectedACK)) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .ringMismatch)
        }
        XCTAssertEqual(try Data(contentsOf: wrongFile), before)
        XCTAssertEqual(try ringA.receipt(1), original)
    }

    func testAppendAndWriteFailuresDoNotLeavePartialHistory() throws {
        let original = try seed()
        for point in [PairedHistoryStore.Checkpoint.append, .write] {
            let failing = store("ring-a") { if $0 == point { throw TestError.injected } }
            XCTAssertThrowsError(try failing.receive(frame(state: 0xa4), receivedAt: tick, context: .init(),
                                                     submitACK: unexpectedACK))
            XCTAssertEqual(try ringA.receipt(1), original)
            XCTAssertNil(try ringA.receipt(2))
        }
        try sql("CREATE TRIGGER fail_write BEFORE INSERT ON receipts BEGIN SELECT RAISE(ABORT, 'test'); END;")
        XCTAssertThrowsError(try ringA.receive(frame(state: 0xa4), receivedAt: tick, context: .init(), submitACK: unexpectedACK))
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertNil(try ringA.receipt(2))
        try sql("DROP TRIGGER fail_write")
        XCTAssertEqual(try ringA.receive(frame(state: 0xa4), receivedAt: tick, context: .init()) { _ in true },
                       .retained(ackSubmitted: true))
        XCTAssertEqual(try ringA.receipt(2)?.pageID, 2, "failed transactions did not leave extra page blobs")
    }

    func testFailedInitialAppendCanRetryWithoutReplacingAnyArchive() throws {
        let failing = store("ring-a") { if $0 == .append { throw TestError.injected } }
        XCTAssertThrowsError(try failing.receive(frame(), receivedAt: tick, context: .init(), submitACK: unexpectedACK))
        XCTAssertNil(try ringA.receipt(1))
        XCTAssertEqual(try seed().pageID, 1)
    }

    func testRealCommitFailureWithholdsACKAndRollsBack() throws {
        let original = try seed()
        let reader = try openDatabase(flags: SQLITE_OPEN_READONLY)
        let failing = store("ring-a") { point in
            if point == .synchronize {
                // In rollback-journal mode, a reader holding a shared lock blocks the writer's commit.
                try self.exec("BEGIN; SELECT id FROM receipts;", in: reader)
            }
        }
        defer { sqlite3_close(reader) }
        XCTAssertThrowsError(try failing.receive(frame(state: 0xa4), receivedAt: tick, context: .init(),
                                                 submitACK: unexpectedACK)) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .sqlite(SQLITE_BUSY))
        }
        try exec("ROLLBACK", in: reader)
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertNil(try ringA.receipt(2))
    }

    func testReadbackMustMatchReceiptToTheExactPageBeforeACK() throws {
        let original = try seed()
        let failing = store("ring-a") { point in
            if point == .readback { try self.sql("UPDATE receipts SET page_id = 1 WHERE id = 2") }
        }
        XCTAssertThrowsError(try failing.receive(frame(state: 0xa4), receivedAt: tick, context: .init(),
                                                 submitACK: unexpectedACK)) {
            XCTAssertEqual($0 as? PairedHistoryStore.Failure, .readbackMismatch)
        }
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertEqual(try ringA.receipt(2)?.pageID, 1, "the fault changed the actual on-disk association")
    }

    func testReadbackErrorWithholdsACKEvenAfterCommit() throws {
        let original = try seed()
        let failing = store("ring-a") { if $0 == .readback { throw TestError.injected } }
        XCTAssertThrowsError(try failing.receive(frame(state: 0xa4), receivedAt: tick, context: .init(),
                                                 submitACK: unexpectedACK))
        XCTAssertEqual(try ringA.receipt(1), original)
        XCTAssertEqual(try ringA.receipt(2)?.page.wire, Data(frame(state: 0xa4)))
    }

    private func unexpectedACK(_ bytes: [UInt8]) -> Bool {
        XCTFail("Unexpected ACK: \(bytes)")
        return true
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
