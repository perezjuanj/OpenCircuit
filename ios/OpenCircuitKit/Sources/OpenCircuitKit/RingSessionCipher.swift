// RingConn Gen 3 FR05.014 post-auth SESSION layer (#458).
//
// After the `81 01` AUTH-OK, the ring's BLE frames are encrypted with RAW ChaCha20 (RFC 7539,
// no Poly1305 tag) — RingConn patched flutter_blue_plus to XOR frames with a ChaCha20 keystream
// at the GATT layer. On the wire (char 0x0802 TX / 0x0804 RX):
//
//     TX (app→ring): <header4> <ciphertext>   header = 0x80000000 | txCtr  (BE; top bit = TX)
//     RX (ring→app): <header4> <ciphertext>   header = rxCtr               (BE)
//
// len(ciphertext) == len(plaintext); no tag. Encrypt == decrypt (stream XOR).
//
// 🟢 KEY + NONCE — confirmed against captured (key, iv) from the official app (hook on the
// ChaCha XOR at libapp.so+0x451d3cc, cross-checked with the BLAKE2s worker; same connection):
//
//     linkKey = BLAKE2s_256( (rand4 ⊕ MAC6[5]) ‖ MAC6 )     # the SAME digest as the auth reply,
//                                                           # taken whole (auth uses only [29:32])
//     key     = linkKey                                      # full 32-byte ChaCha20 key
//     nonce12 = linkKey[4:12] ‖ header4                      # 8 key bytes ‖ 4-byte BE wire header
//     ChaCha block counter = 1                               # RFC 7539 AEAD convention (block 0
//                                                            # reserved) even though there's no tag
//
// 🟢 counter = 1 recovered offline from the official app's own HCI btsnoop: all 7 captured opens
// across 7 connections decrypt to `02 00 0d 2b <cur4> 03 01 38 3d b6 42 <xor>` and RX frames to
// clean `82 00 00 82` acks / structured data ONLY at counter 1; counter 0 yields garbage. (The
// earlier "counter 0" was never checked against real ciphertext — that was the noAck bug.)
// There is no `dev3` / `challenge8 ‖ field12` — an earlier static guess misread the hash buffer's
// zero padding. linkKey verified: BLAKE2s(preimage)[29:32] == the auth reply digest.

import Foundation

public struct RingSessionCipher {
    public let linkKey: [UInt8]   // 32-byte ChaCha20 key = full auth digest

    /// linkKey = BLAKE2s( (rand4 ⊕ mac6[5]) ‖ mac6 ). `rand4` = the 4 challenge bytes (challenge
    /// `81 00 <rand4> 01 <xor>`); this is the same preimage the auth reply is cut from.
    public init(rand4: [UInt8], mac6: [UInt8]) {
        precondition(rand4.count == 4 && mac6.count == 6)
        let x = mac6[5]
        self.linkKey = BLAKE2s.hash(rand4.map { $0 ^ x } + mac6)
    }

    // MARK: - Wire header (prefixes every session frame; last 4 bytes of the nonce)

    public static func txHeader(counter: UInt32) -> [UInt8] { be4(0x8000_0000 | counter) }
    public static func rxHeader(counter: UInt32) -> [UInt8] { be4(counter) }
    private static func be4(_ n: UInt32) -> [UInt8] {
        [UInt8(n >> 24), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]
    }

    func nonce(header4: [UInt8]) -> [UInt8] { Array(linkKey[4..<12]) + header4 }

    /// ChaCha20 initial block counter — the ring starts the keystream at block 1, not 0.
    static let blockCounter: UInt32 = 1

    // MARK: - seal / open  (raw ChaCha20 stream — symmetric, no tag)

    /// Ciphertext for `plaintext` under frame `header4` (caller writes `header4 ‖ ct`). len preserved.
    public func seal(plaintext: [UInt8], header4: [UInt8]) -> [UInt8] {
        ChaCha20.xor(plaintext, key: linkKey, nonce: nonce(header4: header4), counter: Self.blockCounter)
    }

    /// Plaintext for an RX frame `header4 ‖ ct` (stream cipher ⇒ open == seal).
    public func open(frame: [UInt8]) -> [UInt8]? {
        guard frame.count >= 4 else { return nil }
        return ChaCha20.xor(Array(frame[4...]), key: linkKey,
                            nonce: nonce(header4: Array(frame[0..<4])), counter: Self.blockCounter)
    }
}
