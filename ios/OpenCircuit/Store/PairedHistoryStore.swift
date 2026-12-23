import Foundation
import OpenCircuitKit
import SQLite3

/// A separate Application Support archive per CoreBluetooth ring identifier. Each transaction
/// inserts one receipt, sharing the page blob only for identical wire bytes and source context.
struct PairedHistoryStore {
    private static let directoryName = "PairedHistory"
    static let receiptLimit = 4_096
    private static let pruneBatchSize = 256

    struct Context: Codable, Equatable {
        var layout: PairedHistory.Layout = .paired47
        var sourceProfile: String?
        var firmware: String?
        var generation: String?
        var correctionSeconds: Int?
        var openChannel: UInt8?
    }

    struct Page: Codable, Equatable {
        let wire: Data
        let context: Context
        let disposition: PairedHistory.Disposition
    }

    struct Receipt: Equatable {
        let id: Int64
        let pageID: Int64
        let receivedAt: Date
        let page: Page
    }

    enum Failure: Error, Equatable {
        case archiveLocation, schema, ringMismatch, readbackMismatch, sqlite(Int32)
    }

    enum Checkpoint: Equatable {
        case append, write, synchronize, readback
    }

    private let namespace: String
    private let directory: URL?
    private let checkpoint: (Checkpoint) throws -> Void

    init(namespace: String, directory: URL? = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
    ).first?.appendingPathComponent(PairedHistoryStore.directoryName, isDirectory: true),
         checkpoint: @escaping (Checkpoint) throws -> Void = { _ in }) {
        self.namespace = namespace
        self.directory = directory
        self.checkpoint = checkpoint
    }

    private var archiveURL: URL {
        get throws {
            guard let directory, !namespace.isEmpty, namespace.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }) else { throw Failure.archiveLocation }
            return directory.appendingPathComponent(namespace).appendingPathExtension("sqlite3")
        }
    }

    @discardableResult
    func archive(_ wire: [UInt8], receivedAt: Date, context: Context) throws -> Receipt {
        let decoding = PairedHistory.decode(wire, layout: context.layout)
        let page = Page(wire: Data(wire), context: context, disposition: decoding.disposition)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(page)
        let url = try archiveURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if try isMissing(url) { try initializeArchive(at: url) }
        let receipt = try append(page, payload: payload, at: receivedAt, url: url)

        try checkpoint(.readback)
        guard let stored = try readReceipt(receipt.id), stored.receipt == receipt, stored.payload == payload else {
            throw Failure.readbackMismatch
        }
        return receipt
    }

    func receipt(_ id: Int64) throws -> Receipt? { try readReceipt(id)?.receipt }

    func removeArchive() throws {
        let url = try archiveURL
        for suffix in ["-journal", "-wal", "-shm", ""] {
            try Self.removeIfPresent(URL(fileURLWithPath: url.path + suffix))
        }
    }

    static func removeAll(in applicationSupport: URL) throws {
        try removeIfPresent(applicationSupport.appendingPathComponent(directoryName, isDirectory: true))
    }

    private static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    private func isMissing(_ url: URL) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.archiveLocation }
            return false
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return true
        }
    }

    private func append(_ page: Page, payload: Data, at receivedAt: Date, url: URL) throws -> Receipt {
        let db = try Database(url, flags: SQLITE_OPEN_READWRITE)
        try db.run("PRAGMA foreign_keys = ON;")
        try db.run("BEGIN IMMEDIATE")
        try validate(db)
        try checkpoint(.append)
        try db.statement("INSERT INTO pages(payload) VALUES (?) ON CONFLICT(payload) DO NOTHING") { statement in
            try Database.bind(payload, at: 1, to: statement)
            try Database.check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
        let pageID = try db.statement("SELECT id FROM pages WHERE payload = ?") { statement in
            try Database.bind(payload, at: 1, to: statement)
            try Database.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            return sqlite3_column_int64(statement, 0)
        }
        try checkpoint(.write)
        try db.statement("INSERT INTO receipts(page_id, received_at) VALUES (?, ?)") { statement in
            try Database.check(sqlite3_bind_int64(statement, 1, pageID))
            try Database.check(sqlite3_bind_double(statement, 2, receivedAt.timeIntervalSinceReferenceDate))
            try Database.check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
        let receipt = Receipt(id: sqlite3_last_insert_rowid(db.handle), pageID: pageID,
                              receivedAt: receivedAt, page: page)
        try pruneIfNeeded(db)
        try checkpoint(.synchronize)
        try db.run("COMMIT")
        return receipt
    }

    private func pruneIfNeeded(_ db: Database) throws {
        // Trim in batches and let SQLite reuse freed pages on later appends.
        let limitExceeded = try db.statement("""
            SELECT id FROM receipts ORDER BY id DESC LIMIT 1 OFFSET \(Self.receiptLimit)
            """) { statement in
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return false }
            try Database.check(step, expecting: SQLITE_ROW)
            return true
        }
        guard limitExceeded else { return }
        try db.run("""
            DELETE FROM receipts WHERE id <= (
                SELECT id FROM receipts ORDER BY id DESC LIMIT 1
                OFFSET \(Self.receiptLimit - Self.pruneBatchSize)
            );
            DELETE FROM pages WHERE id NOT IN (SELECT page_id FROM receipts);
            """)
    }

    private func initializeArchive(at url: URL) throws {
        // Publish only a complete schema. An interrupted first open must not leave an empty file
        // at the archive path, where it would be indistinguishable from lost existing history.
        let staged = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).sqlite3")
        defer { try? FileManager.default.removeItem(at: staged) }
        try createSchema(at: staged)
        try FileManager.default.moveItem(at: staged, to: url)
    }

    private func createSchema(at url: URL) throws {
        let db = try Database(url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.run("BEGIN IMMEDIATE;")
        try db.run("""
            CREATE TABLE archive (ring BLOB NOT NULL);
            CREATE TABLE pages (id INTEGER PRIMARY KEY, payload BLOB NOT NULL UNIQUE);
            CREATE TABLE receipts (id INTEGER PRIMARY KEY, page_id INTEGER NOT NULL REFERENCES pages(id),
                                   received_at REAL NOT NULL);
            PRAGMA user_version = 1;
            """)
        try db.statement("INSERT INTO archive(ring) VALUES (?)") { statement in
            try Database.bind(Data(namespace.utf8), at: 1, to: statement)
            try Database.check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
        try db.run("COMMIT")
    }

    private func validate(_ db: Database) throws {
        try db.statement("PRAGMA user_version") { statement in
            try Database.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            guard sqlite3_column_int(statement, 0) == 1 else { throw Failure.schema }
        }
        try db.statement("SELECT ring FROM archive") { statement in
            try Database.check(sqlite3_step(statement), expecting: SQLITE_ROW)
            guard Database.blob(at: 0, from: statement) == Data(namespace.utf8) else { throw Failure.ringMismatch }
            try Database.check(sqlite3_step(statement), expecting: SQLITE_DONE)
        }
    }

    private func readReceipt(_ id: Int64) throws -> (receipt: Receipt, payload: Data)? {
        let db = try Database(try archiveURL, flags: SQLITE_OPEN_READONLY)
        try validate(db)
        return try db.statement("""
            SELECT receipts.page_id, receipts.received_at, pages.payload
            FROM receipts JOIN pages ON pages.id = receipts.page_id WHERE receipts.id = ?
            """) { statement in
            try Database.check(sqlite3_bind_int64(statement, 1, id))
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return nil }
            try Database.check(step, expecting: SQLITE_ROW)
            guard let payload = Database.blob(at: 2, from: statement) else { throw Failure.schema }
            let page = try JSONDecoder().decode(Page.self, from: payload)
            let receivedAt = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 1))
            let receipt = Receipt(id: id, pageID: sqlite3_column_int64(statement, 0), receivedAt: receivedAt, page: page)
            return (receipt, payload)
        }
    }

    private final class Database {
        let handle: OpaquePointer

        init(_ url: URL, flags: Int32) throws {
            var db: OpaquePointer?
            let result = sqlite3_open_v2(url.path, &db, flags, nil)
            guard result == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw Failure.sqlite(result)
            }
            handle = db
        }

        deinit { sqlite3_close(handle) }

        func run(_ sql: String) throws { try Self.check(sqlite3_exec(handle, sql, nil, nil, nil)) }

        func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
            var statement: OpaquePointer?
            try Self.check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
            guard let statement else { throw Failure.schema }
            defer { sqlite3_finalize(statement) }
            return try body(statement)
        }

        static func check(_ code: Int32, expecting expected: Int32 = SQLITE_OK) throws {
            guard code == expected else { throw Failure.sqlite(code) }
        }

        static func bind(_ data: Data, at index: Int32, to statement: OpaquePointer) throws {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try data.withUnsafeBytes { buffer in
                try check(sqlite3_bind_blob64(statement, index, buffer.baseAddress, UInt64(buffer.count), transient))
            }
        }

        static func blob(at index: Int32, from statement: OpaquePointer) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        }
    }
}
