import Foundation
import XCTest
@testable import OpenCircuitKit

final class PairedHistoryTests: XCTestCase {
    private struct Vector: Decodable {
        let name: String
        let wireHex: String
        let disposition: String
        let expected: [Expected]
    }

    private struct Expected: Decodable {
        let counter: UInt32
        let state: UInt8
        let flags: UInt8
        let completedCount: UInt16
        let secondaryCount: UInt16
        let pairs: [[UInt16]]
        let padding: UInt8
    }

    func testInventedWireVectorsPreserveExactBytesAndMechanicalFields() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "PairedHistoryVectors", withExtension: "json"))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let vectors = try decoder.decode([Vector].self, from: Data(contentsOf: url))
        XCTAssertEqual(vectors.count, 15)
        for vector in vectors {
            let hex = Array(vector.wireHex.utf8)
            let wire = try stride(from: 0, to: hex.count, by: 2).map { offset in
                try XCTUnwrap(UInt8(String(decoding: hex[offset..<(offset + 2)], as: UTF8.self), radix: 16))
            }
            let decoded = PairedHistory.decode(wire, layout: .paired47)
            switch vector.disposition {
            case "supported-layout":
                guard case .supported(let records) = decoded else { return XCTFail(vector.name) }
                XCTAssertEqual(records.count, vector.expected.count, vector.name)
                for (index, entry) in zip(records, vector.expected).enumerated() {
                    let (record, expected) = entry
                    let offset = 3 + index * 47
                    XCTAssertEqual(record.raw, Data(wire[offset..<(offset + 47)]), vector.name)
                    XCTAssertEqual(record.counterLow24, expected.counter & 0x00ff_ffff, vector.name)
                    XCTAssertEqual(record.state, expected.state, vector.name)
                    XCTAssertEqual(record.flags, expected.flags, vector.name)
                    XCTAssertEqual(record.upperFlags, expected.flags >> 1, vector.name)
                    XCTAssertEqual(record.lowFlag, expected.flags & 1, vector.name)
                    XCTAssertEqual(record.completedCount, expected.completedCount, vector.name)
                    XCTAssertEqual(record.secondaryCount, expected.secondaryCount, vector.name)
                    XCTAssertEqual(record.pairs.count, 15, vector.name)
                    XCTAssertEqual(record.pairs.map { [$0.a, $0.b] }, expected.pairs, vector.name)
                    XCTAssertEqual(record.padding, expected.padding, vector.name)
                    XCTAssertNil(record.generationTime, vector.name)
                }
                if vector.name == "multi-record-boundary" {
                    XCTAssertEqual(records.map(\.completedCount), [10, 15])
                }
                XCTAssertEqual(PairedHistory.decode(wire, layout: .unrecognized), .quarantined(.unknownLayout))
            case "invalid-checksum": XCTAssertEqual(decoded, .quarantined(.invalidChecksum), vector.name)
            case "unsupported-geometry": XCTAssertEqual(decoded, .quarantined(.unsupportedGeometry), vector.name)
            case "unsupported-opcode": XCTAssertEqual(decoded, .quarantined(.unsupportedOpcode), vector.name)
            default: XCTFail("Unexpected test disposition: \(vector.disposition)")
            }
        }
    }
}
