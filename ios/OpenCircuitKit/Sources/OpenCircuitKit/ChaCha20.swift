// ChaCha20 (RFC 7539) raw keystream — CryptoKit only exposes ChaChaPoly (AEAD), but the
// RingConn Gen 3 FR05.014 link layer uses the RAW ChaCha20 stream (no Poly1305 tag): the
// app patched flutter_blue_plus to XOR BLE frames with a ChaCha20 keystream at the GATT
// layer (#458). 32-byte key, 12-byte nonce, 32-bit block counter. Verified against the
// RFC 7539 §2.3.2 block KAT in tests.

import Foundation

public enum ChaCha20 {
    private static let constants: [UInt32] = [0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574]

    @inline(__always) private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
    }
    @inline(__always) private static func le32(_ b: ArraySlice<UInt8>) -> UInt32 {
        let i = b.startIndex
        return UInt32(b[i]) | (UInt32(b[i+1]) << 8) | (UInt32(b[i+2]) << 16) | (UInt32(b[i+3]) << 24)
    }

    private static func block(key: [UInt8], nonce: [UInt8], counter: UInt32) -> [UInt8] {
        var s = [UInt32](repeating: 0, count: 16)
        s[0] = constants[0]; s[1] = constants[1]; s[2] = constants[2]; s[3] = constants[3]
        for i in 0..<8 { s[4 + i] = le32(key[(i*4)..<(i*4+4)]) }
        s[12] = counter
        for i in 0..<3 { s[13 + i] = le32(nonce[(i*4)..<(i*4+4)]) }

        var v = s
        @inline(__always) func qr(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            v[a] = v[a] &+ v[b]; v[d] = rotl(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d]; v[b] = rotl(v[b] ^ v[c], 12)
            v[a] = v[a] &+ v[b]; v[d] = rotl(v[d] ^ v[a], 8)
            v[c] = v[c] &+ v[d]; v[b] = rotl(v[b] ^ v[c], 7)
        }
        for _ in 0..<10 {
            qr(0, 4, 8, 12); qr(1, 5, 9, 13); qr(2, 6, 10, 14); qr(3, 7, 11, 15)   // columns
            qr(0, 5, 10, 15); qr(1, 6, 11, 12); qr(2, 7, 8, 13); qr(3, 4, 9, 14)   // diagonals
        }
        var out = [UInt8](); out.reserveCapacity(64)
        for i in 0..<16 {
            let w = v[i] &+ s[i]
            out.append(UInt8(w & 0xff)); out.append(UInt8((w >> 8) & 0xff))
            out.append(UInt8((w >> 16) & 0xff)); out.append(UInt8((w >> 24) & 0xff))
        }
        return out
    }

    /// `data` XOR ChaCha20 keystream(key, nonce, starting block `counter`). Encrypt == decrypt.
    public static func xor(_ data: [UInt8], key: [UInt8], nonce: [UInt8], counter: UInt32 = 0) -> [UInt8] {
        precondition(key.count == 32 && nonce.count == 12)
        var out = [UInt8](); out.reserveCapacity(data.count)
        var ctr = counter
        var ks = [UInt8]()
        var ki = 0
        for b in data {
            if ki == ks.count { ks = block(key: key, nonce: nonce, counter: ctr); ctr &+= 1; ki = 0 }
            out.append(b ^ ks[ki]); ki += 1
        }
        return out
    }
}
