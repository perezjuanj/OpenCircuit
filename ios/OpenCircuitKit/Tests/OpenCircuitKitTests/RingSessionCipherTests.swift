import XCTest
@testable import OpenCircuitKit

/// FR05.014 session cipher (#458): raw ChaCha20 (RFC 7539). Key + nonce are confirmed against a
/// real captured (key, iv) from the official app; the vector below is synthetic (no personal data).
final class RingSessionCipherTests: XCTestCase {
    // Synthetic: rand4 01020304, mac aabbccddeeff → linkKey / keystream computed independently.
    private let rand4: [UInt8] = [0x01, 0x02, 0x03, 0x04]
    private let mac6: [UInt8] = [0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]
    private let linkKeyHex = "dfaf1a8ac815dc6f61e49cb91de743304e997df5d430dfb039fc4187026ba79f"

    /// RFC 7539 §2.3.2 block-function known-answer test — proves the ChaCha20 port is correct.
    func testChaCha20KAT() {
        let key = (0..<32).map { UInt8($0) }
        let nonce: [UInt8] = [0, 0, 0, 0x09, 0, 0, 0, 0x4a, 0, 0, 0, 0]
        let ks = ChaCha20.xor([UInt8](repeating: 0, count: 64), key: key, nonce: nonce, counter: 1)
        let expected = "10f1e7e4d13b5915500fdd1fa32071c4" +
                       "c7d1f4c733c068030422aa9ac3d46c4e" +
                       "d2826446079faa0914c2d705d98b02a2" +
                       "b5129cd1de164eb9cbd083e8a2503c4e"
        XCTAssertEqual(ks.map { String(format: "%02x", $0) }.joined(), expected)
    }

    func testHeaders() {
        XCTAssertEqual(RingSessionCipher.txHeader(counter: 0), [0x80, 0x00, 0x00, 0x00])
        XCTAssertEqual(RingSessionCipher.txHeader(counter: 1), [0x80, 0x00, 0x00, 0x01])
        XCTAssertEqual(RingSessionCipher.rxHeader(counter: 0), [0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(RingSessionCipher.rxHeader(counter: 5), [0x00, 0x00, 0x00, 0x05])
    }

    /// linkKey = BLAKE2s((rand4 ⊕ mac[5]) ‖ mac) — deterministic, 32 bytes, matches the independent value.
    func testKeyDerivation() {
        let a = RingSessionCipher(rand4: rand4, mac6: mac6)
        XCTAssertEqual(a.linkKey.count, 32)
        XCTAssertEqual(a.linkKey.map { String(format: "%02x", $0) }.joined(), linkKeyHex)
        XCTAssertEqual(a.linkKey, RingSessionCipher(rand4: rand4, mac6: mac6).linkKey)  // deterministic
    }

    /// nonce = linkKey[4:12] ‖ header4 (the confirmed layout).
    func testNonceIsKeyPrefixPlusHeader() {
        let cipher = RingSessionCipher(rand4: rand4, mac6: mac6)
        let header = RingSessionCipher.txHeader(counter: 0)
        XCTAssertEqual(cipher.nonce(header4: header), Array(cipher.linkKey[4..<12]) + header)
    }

    /// End-to-end KAT: seal(`d0 00 00`) at TX frame 0 (block counter 1) == independently-computed `cf9a60`.
    func testSealKAT() {
        let cipher = RingSessionCipher(rand4: rand4, mac6: mac6)
        let ct = cipher.seal(plaintext: [0xd0, 0x00, 0x00], header4: RingSessionCipher.txHeader(counter: 0))
        XCTAssertEqual(ct.map { String(format: "%02x", $0) }.joined(), "cf9a60")
    }

    func testSealOpenRoundtrip() {
        let cipher = RingSessionCipher(rand4: rand4, mac6: mac6)
        for pt in [[0xd0, 0x00, 0x00] as [UInt8], Array(0..<40).map { UInt8($0) }] {
            for ctr in [UInt32(0), 1, 7] {
                let header = RingSessionCipher.txHeader(counter: ctr)
                let ct = cipher.seal(plaintext: pt, header4: header)
                XCTAssertEqual(ct.count, pt.count)                       // stream: no tag, no growth
                XCTAssertEqual(cipher.open(frame: header + ct), pt)
            }
        }
    }
}
