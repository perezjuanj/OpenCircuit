import XCTest
@testable import OpenCircuitKit

/// The MAC every auth reply is computed from, across System ID layouts. Synthetic MAC.
final class RingAuthSystemIDTests: XCTestCase {
    private let mac: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0xC3, 0x84]
    private let ringName = "RingConn Gen3-C384"

    func testEveryLayoutTheNameConfirmsGivesTheSameMAC() {
        let layouts: [[UInt8]] = [
            [0x02, 0x11, 0x22, 0xFF, 0xFE, 0x33, 0xC3, 0x84],
            [0x84, 0xC3, 0x33, 0xFE, 0xFF, 0x22, 0x11, 0x02],
            [0x84, 0xC3, 0x33, 0x00, 0x00, 0x22, 0x11, 0x02],
            [0x84, 0xC3, 0x33, 0x22, 0x11, 0x02],
            mac,
        ]
        for l in layouts { XCTAssertEqual(RingAuth.macFromSystemID(l, advertisedName: ringName), mac, "\(l)") }
    }

    /// The first frame is a Gen 3 FR05.014's reply to `01 00 01` (2026-12-23); the second is legacy.
    func testOnlyTheEncryptedChallengeIsRecognised() {
        let encrypted: [UInt8] = [0x81, 0x00, 0x54, 0xEB, 0x6F, 0xC1, 0x01, 0x91]
        XCTAssertTrue(RingAuth.isEncryptedChallenge(encrypted))
        XCTAssertFalse(RingAuth.isEncryptedChallenge([0x81, 0x00, 0xB0, 0x31]))
        XCTAssertFalse(RingAuth.isEncryptedChallenge(encrypted.dropLast() + [0x00]), "bad checksum")
        XCTAssertFalse(RingAuth.isEncryptedChallenge([]))
    }

    func testANameThatSettlesNothingKeepsThePlainReading() {
        let odd: [UInt8] = [1, 2, 3, 0, 0, 4, 5, 6]
        for n in [nil, "RingConn", "RingConn Gen3-FFFF"] {
            XCTAssertEqual(RingAuth.macFromSystemID(odd, advertisedName: n), RingAuth.macFromSystemID(odd))
        }
    }
}
