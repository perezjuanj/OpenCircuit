// BLAKE2s — 256-bit cryptographic hash (RFC 7693). Self-contained, unkeyed.
//
// The RingConn Gen 3 FR05.014 per-connection auth hashes with BLAKE2s (not SM3 —
// that's the Gen 2 / pairing path). CryptoKit has no BLAKE2, so this is a minimal
// port, verified against the RFC 7693 `BLAKE2s("abc")` KAT in tests. Only the
// unkeyed 32-byte digest is needed; no key/salt/personalization.

import Foundation

public enum BLAKE2s {
    private static let IV: [UInt32] = [
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
        0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
    ]
    private static let SIGMA: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    @inline(__always) private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }

    /// 32-byte BLAKE2s digest of `input` (unkeyed).
    public static func hash(_ input: [UInt8], digestSize: Int = 32) -> [UInt8] {
        var h = IV
        h[0] ^= 0x0101_0000 ^ UInt32(digestSize)   // params: keylen 0, fanout/depth 1

        // Process full 64-byte blocks, leaving the final (possibly partial) block for last.
        var counter: UInt64 = 0
        var offset = 0
        while input.count - offset > 64 {
            counter &+= 64
            compress(&h, block: input, at: offset, counter: counter, last: false)
            offset += 64
        }
        // Final block: pad the remaining bytes to 64 with zeros.
        var last = [UInt8](repeating: 0, count: 64)
        let remaining = input.count - offset
        for i in 0..<remaining { last[i] = input[offset + i] }
        counter &+= UInt64(remaining)
        compress(&h, block: last, at: 0, counter: counter, last: true)

        var out = [UInt8](); out.reserveCapacity(digestSize)
        for i in 0..<8 {
            out.append(UInt8(h[i] & 0xff))
            out.append(UInt8((h[i] >> 8) & 0xff))
            out.append(UInt8((h[i] >> 16) & 0xff))
            out.append(UInt8((h[i] >> 24) & 0xff))
        }
        return Array(out.prefix(digestSize))
    }

    private static func compress(_ h: inout [UInt32], block: [UInt8], at off: Int,
                                 counter: UInt64, last: Bool) {
        var m = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            let o = off + i * 4
            m[i] = UInt32(block[o]) | (UInt32(block[o+1]) << 8)
                 | (UInt32(block[o+2]) << 16) | (UInt32(block[o+3]) << 24)
        }
        var v = [UInt32](repeating: 0, count: 16)
        for i in 0..<8 { v[i] = h[i]; v[i + 8] = IV[i] }
        v[12] ^= UInt32(counter & 0xffff_ffff)
        v[13] ^= UInt32(counter >> 32)
        if last { v[14] ^= 0xffff_ffff }

        @inline(__always) func G(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt32, _ y: UInt32) {
            v[a] = v[a] &+ v[b] &+ x; v[d] = rotr(v[d] ^ v[a], 16)
            v[c] = v[c] &+ v[d];      v[b] = rotr(v[b] ^ v[c], 12)
            v[a] = v[a] &+ v[b] &+ y; v[d] = rotr(v[d] ^ v[a], 8)
            v[c] = v[c] &+ v[d];      v[b] = rotr(v[b] ^ v[c], 7)
        }
        for r in 0..<10 {
            let s = SIGMA[r]
            G(0, 4, 8, 12, m[s[0]], m[s[1]])
            G(1, 5, 9, 13, m[s[2]], m[s[3]])
            G(2, 6, 10, 14, m[s[4]], m[s[5]])
            G(3, 7, 11, 15, m[s[6]], m[s[7]])
            G(0, 5, 10, 15, m[s[8]], m[s[9]])
            G(1, 6, 11, 12, m[s[10]], m[s[11]])
            G(2, 7, 8, 13, m[s[12]], m[s[13]])
            G(3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }
}
