import XCTest
@testable import OpenCircuitKit

/// FR05.014 (Gen 3 encrypted, #458) auth: reply = BLAKE2s((chal ⊕ mac[5]) ‖ mac6)[29..31].
/// Synthetic MAC (ends AE:AE so the mac[5] xor-key reading is unambiguous). Vectors computed with
/// the reference `desktop/fr05_014_auth.py` (recipe confirmed end-to-end on hardware).
final class FR05014AuthTests: XCTestCase {

    /// RFC 7693 known-answer test — proves the BLAKE2s port is correct.
    func testBlake2sKAT() {
        XCTAssertEqual(
            BLAKE2s.hash(Array("abc".utf8)).map { String(format: "%02x", $0) }.joined(),
            "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982")
        XCTAssertEqual(
            BLAKE2s.hash([]).map { String(format: "%02x", $0) }.joined(),
            "69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9")
    }

    private let mac: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0xAE, 0xAE]

    func testEncryptedResponseAndFrame() {
        // challenge frame 81 00 11 22 33 44 01 <xor>
        let body: [UInt8] = [0x81, 0x00, 0x11, 0x22, 0x33, 0x44, 0x01]
        let frame = body + [body.reduce(0, ^)]
        XCTAssertTrue(RingAuth.isEncryptedChallenge(frame))
        XCTAssertEqual(RingAuth.encryptedChallengeBytes(frame), [0x11, 0x22, 0x33, 0x44])

        let r = RingAuth.encryptedResponse(challenge: [0x11, 0x22, 0x33, 0x44], mac: mac)
        XCTAssertEqual(r, [0x0e, 0x36, 0xd8])

        // reply frame 01 01 0e 36 d8 <xor=e0>
        let auth = RingAuth.encryptedAuthCommand(challengeFrame: frame, mac: mac)
        XCTAssertEqual(auth, [0x01, 0x01, 0x0e, 0x36, 0xd8, 0xe0])
        XCTAssertEqual(auth?.dropLast().reduce(0, ^), auth?.last, "trailer is the frame XOR")
    }

    func testRefusesNonChallengeAndMissingMAC() {
        XCTAssertNil(RingAuth.encryptedAuthCommand(challengeFrame: [0x81, 0x00, 0xb0, 0x31], mac: mac))
        let frame: [UInt8] = { let b: [UInt8] = [0x81, 0x00, 1, 2, 3, 4, 0x01]; return b + [b.reduce(0, ^)] }()
        // a short MAC yields nil (no reply), not a bogus [0,0,0] that the ring would reject anyway
        XCTAssertNil(RingAuth.encryptedResponse(challenge: [1, 2, 3, 4], mac: [0x01, 0x02]))
        XCTAssertNil(RingAuth.encryptedAuthCommand(challengeFrame: frame, mac: [0x01, 0x02]))
        XCTAssertNotNil(RingAuth.encryptedAuthCommand(challengeFrame: frame, mac: mac))
    }

    func testIsEncryptedChallengeEdgeCases() {
        let c: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        func framed(_ b: [UInt8]) -> [UInt8] { b + [b.reduce(0, ^)] }

        // valid
        XCTAssertTrue(RingAuth.isEncryptedChallenge(framed([0x81, 0x00] + c + [0x01])))
        // wrong version byte (byte[6] != 0x01 → legacy/other, must not be taken as encrypted)
        XCTAssertFalse(RingAuth.isEncryptedChallenge(framed([0x81, 0x00] + c + [0x02])))
        // frame longer than 8 bytes
        XCTAssertFalse(RingAuth.isEncryptedChallenge(framed([0x81, 0x00] + c + [0x01, 0x00])))
        // frame shorter than 8 bytes
        XCTAssertFalse(RingAuth.isEncryptedChallenge([0x81, 0x00, 0x11, 0x22, 0x01]))
        // bad XOR trailer
        var bad = framed([0x81, 0x00] + c + [0x01]); bad[7] ^= 0xFF
        XCTAssertFalse(RingAuth.isEncryptedChallenge(bad))
    }
}
