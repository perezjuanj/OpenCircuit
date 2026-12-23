import Foundation

/// Byte-preserving view of the selected 47-byte history layout (PROTOCOL.md §5.2).
/// The layout gives no historical clock writer, time base, or physical meaning to the codes.
public enum PairedHistory {
    public enum Layout: String, Codable, Sendable {
        case paired47
        case unrecognized
    }

    public enum QuarantineReason: String, Codable, Sendable {
        case invalidChecksum
        case unsupportedGeometry
        case unsupportedOpcode
        case unknownLayout
    }

    public enum Disposition: Equatable, Codable, Sendable {
        case supported
        case quarantined(QuarantineReason)
    }

    public struct Pair: Equatable, Sendable {
        public let a: UInt16
        public let b: UInt16
    }

    public struct Record: Equatable, Sendable {
        public let raw: Data
        public let counterLow24: UInt32
        public let state: UInt8
        public let flags: UInt8
        public var upperFlags: UInt8 { flags >> 1 }
        public var lowFlag: UInt8 { flags & 1 }
        public let completedCount: UInt16
        public let secondaryCount: UInt16
        public let pairs: [Pair]
        public let padding: UInt8
        public var generationTime: Date? { nil }

        fileprivate init(_ bytes: ArraySlice<UInt8>) {
            let offset = bytes.startIndex
            raw = Data(bytes)
            counterLow24 = bytes.dropFirst().prefix(3).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            state = bytes[offset + 4]
            flags = bytes[offset + 5]
            completedCount = (UInt16(bytes[offset + 6]) << 5) | UInt16(bytes[offset + 7] >> 3)
            secondaryCount = (UInt16(bytes[offset + 7] & 7) << 8) | UInt16(bytes[offset + 8])
            let codes = PPGTrend.samples(from: Data(bytes.dropFirst(9)))
            pairs = stride(from: 0, to: codes.count, by: 2).map {
                Pair(a: UInt16(codes[$0]), b: UInt16(codes[$0 + 1]))
            }
            padding = bytes[offset + 46] & 0x0F
        }
    }

    public enum Decoding: Equatable, Sendable {
        case supported([Record])
        case quarantined(QuarantineReason)

        public var disposition: Disposition {
            switch self {
            case .supported: return .supported
            case .quarantined(let reason): return .quarantined(reason)
            }
        }
    }

    public static func decode(_ wire: [UInt8], layout: Layout) -> Decoding {
        guard Frame.isValid(wire) else { return .quarantined(.invalidChecksum) }
        guard wire.first == EpochRecord.ppgOpcode else { return .quarantined(.unsupportedOpcode) }
        let recordSize = EpochRecord.ppgRecordSize
        guard wire.count >= 4 + recordSize, (wire.count - 4).isMultiple(of: recordSize) else {
            return .quarantined(.unsupportedGeometry)
        }
        guard layout == .paired47 else { return .quarantined(.unknownLayout) }
        return .supported(stride(from: 3, to: wire.count - 1, by: recordSize).map { offset in
            Record(wire[offset..<(offset + recordSize)])
        })
    }
}
