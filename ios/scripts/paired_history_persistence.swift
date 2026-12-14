import Foundation
import OpenCircuitKit

@main
struct PairedHistoryPersistence {
    static let arrivalCount = 1_200
    static let tick = Date(timeIntervalSinceReferenceDate: 7)
    static let context = PairedHistoryStore.Context(correctionSeconds: 17)

    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { throw Failure.usage }
        let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let store = PairedHistoryStore(namespace: "ring-a", directory: root)
        switch arguments[1] {
        case "write": try write(to: store, root: root)
        case "read": try read(from: store)
        default: throw Failure.usage
        }
    }

    static func write(to store: PairedHistoryStore, root: URL) throws {
        var elapsed: [UInt64] = []
        var earlyBytes: UInt64 = 0
        for index in 0..<arrivalCount {
            let wire = frame(page: index / 2)
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try store.receive(wire, receivedAt: tick, context: context) { $0 == Command.pageAck47 }
            elapsed.append(DispatchTime.now().uptimeNanoseconds - start)
            guard result.ackSubmitted else { throw Failure.write(index) }
            if index == 99 { earlyBytes = try archiveSize(root) }
        }
        let early = latency(elapsed.prefix(100))
        let late = latency(elapsed.suffix(100))
        print("writer pid=\(ProcessInfo.processInfo.processIdentifier) receipts=\(arrivalCount) uniquePages=\(arrivalCount / 2) wireBytes=239")
        print("first100 p50_us=\(early.p50) p95_us=\(early.p95) dbBytes=\(earlyBytes)")
        print("last100 p50_us=\(late.p50) p95_us=\(late.p95) dbBytes=\(try archiveSize(root))")
    }

    static func read(from store: PairedHistoryStore) throws {
        for index in 0..<arrivalCount {
            let id = Int64(index + 1)
            let page = index / 2
            guard let receipt = try store.receipt(id), receipt.id == id, receipt.pageID == Int64(page + 1),
                  receipt.receivedAt == tick, receipt.page.wire == Data(frame(page: page)),
                  receipt.page.context == context, receipt.page.disposition == .supported else {
                throw Failure.read(index)
            }
        }
        guard try store.receipt(Int64(arrivalCount + 1)) == nil else { throw Failure.read(arrivalCount) }
        print("reader pid=\(ProcessInfo.processInfo.processIdentifier) verified all \(arrivalCount) page/receipt associations")
    }

    static func frame(page: Int) -> [UInt8] {
        var body: [UInt8] = [0x47, 0x5a, 0]
        for index in 0..<5 {
            let value = page * 5 + index
            body += [0x0d, 0, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]
            body += Array(repeating: 0xa5, count: 43)
        }
        return body + [Frame.xorTrailer(body)]
    }

    static func archiveSize(_ root: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("ring-a.sqlite3").path)
        guard let size = attributes[.size] as? NSNumber else { throw Failure.size }
        return size.uint64Value
    }

    static func latency(_ elapsed: ArraySlice<UInt64>) -> (p50: UInt64, p95: UInt64) {
        let sorted = elapsed.sorted()
        return (sorted[49] / 1_000, sorted[94] / 1_000)
    }

    enum Failure: Error { case usage, write(Int), read(Int), size }
}
