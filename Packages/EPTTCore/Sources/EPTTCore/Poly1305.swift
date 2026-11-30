import Foundation

/// Poly1305 (RFC 8439 §2.5), used only as a ONE-TIME authenticator: every key authenticates
/// exactly one message. With a uniformly random key that is used once, a forgery succeeds with
/// probability at most 8·⌈L/16⌉ / 2^106 whatever the forger can compute (Bernstein, "The
/// Poly1305-AES message-authentication code", 2005, Theorem 3.3, with the AES term replaced by
/// a true one-time pad). CryptoKit only exposes Poly1305 inside ChaCha20-Poly1305, so this is
/// our own: the 26-bit-limb arithmetic everyone uses, checked against RFC 8439 and OpenSSL.
///
/// No branch or table index depends on the key or the message.
public enum Poly1305 {
    public static let keyLength = 32
    public static let tagLength = 16

    /// The 16-byte tag of `message` under the 32-byte one-time `key` (r ‖ s). The key is ours (32
    /// bytes of a pad cell), never something a peer chose: a wrong length is a programming error.
    public static func tag(key: Data, message: Data) -> Data {
        precondition(key.count == keyLength)
        let k = [UInt8](key), m = [UInt8](message)
        func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
            UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
        }
        // r, clamped (RFC 8439 §2.5.1), in five 26-bit limbs.
        let r0 = UInt64(le32(k, 0) & 0x3ffffff)
        let r1 = UInt64((le32(k, 3) >> 2) & 0x3ffff03)
        let r2 = UInt64((le32(k, 6) >> 4) & 0x3ffc0ff)
        let r3 = UInt64((le32(k, 9) >> 6) & 0x3f03fff)
        let r4 = UInt64((le32(k, 12) >> 8) & 0x00fffff)
        let s1 = r1 * 5, s2 = r2 * 5, s3 = r3 * 5, s4 = r4 * 5
        var h0: UInt64 = 0, h1: UInt64 = 0, h2: UInt64 = 0, h3: UInt64 = 0, h4: UInt64 = 0

        var block = [UInt8](repeating: 0, count: 16)
        var offset = 0
        while offset < m.count {
            let n = min(16, m.count - offset)
            // A full block gets 2^128 added; a short last block gets a 1 byte after its end.
            var high: UInt64 = 1 << 24
            for i in 0..<16 { block[i] = i < n ? m[offset + i] : 0 }
            if n < 16 { block[n] = 1; high = 0 }
            h0 &+= UInt64(le32(block, 0) & 0x3ffffff)
            h1 &+= UInt64((le32(block, 3) >> 2) & 0x3ffffff)
            h2 &+= UInt64((le32(block, 6) >> 4) & 0x3ffffff)
            h3 &+= UInt64((le32(block, 9) >> 6) & 0x3ffffff)
            h4 &+= UInt64(le32(block, 12) >> 8) | high
            // h = h · r mod 2^130 − 5
            let d0 = h0 &* r0 &+ h1 &* s4 &+ h2 &* s3 &+ h3 &* s2 &+ h4 &* s1
            var d1 = h0 &* r1 &+ h1 &* r0 &+ h2 &* s4 &+ h3 &* s3 &+ h4 &* s2
            var d2 = h0 &* r2 &+ h1 &* r1 &+ h2 &* r0 &+ h3 &* s4 &+ h4 &* s3
            var d3 = h0 &* r3 &+ h1 &* r2 &+ h2 &* r1 &+ h3 &* r0 &+ h4 &* s4
            var d4 = h0 &* r4 &+ h1 &* r3 &+ h2 &* r2 &+ h3 &* r1 &+ h4 &* r0
            var c = d0 >> 26; h0 = d0 & 0x3ffffff
            d1 &+= c; c = d1 >> 26; h1 = d1 & 0x3ffffff
            d2 &+= c; c = d2 >> 26; h2 = d2 & 0x3ffffff
            d3 &+= c; c = d3 >> 26; h3 = d3 & 0x3ffffff
            d4 &+= c; c = d4 >> 26; h4 = d4 & 0x3ffffff
            h0 &+= c &* 5; c = h0 >> 26; h0 &= 0x3ffffff
            h1 &+= c
            offset += n
        }
        for i in 0..<16 { block[i] = 0 }

        // Fully carry h.
        var c = h1 >> 26; h1 &= 0x3ffffff
        h2 &+= c; c = h2 >> 26; h2 &= 0x3ffffff
        h3 &+= c; c = h3 >> 26; h3 &= 0x3ffffff
        h4 &+= c; c = h4 >> 26; h4 &= 0x3ffffff
        h0 &+= c &* 5; c = h0 >> 26; h0 &= 0x3ffffff
        h1 &+= c
        // g = h + 5 − 2^130: non-negative exactly when h ≥ p.
        var g0 = h0 &+ 5; c = g0 >> 26; g0 &= 0x3ffffff
        var g1 = h1 &+ c; c = g1 >> 26; g1 &= 0x3ffffff
        var g2 = h2 &+ c; c = g2 >> 26; g2 &= 0x3ffffff
        var g3 = h3 &+ c; c = g3 >> 26; g3 &= 0x3ffffff
        let g4 = h4 &+ c &- (1 << 26)
        // All ones when g is non-negative (take g), zero when it borrowed (keep h).
        let takeG = (g4 >> 63) &- 1
        let keepH = ~takeG
        h0 = (h0 & keepH) | (g0 & takeG)
        h1 = (h1 & keepH) | (g1 & takeG)
        h2 = (h2 & keepH) | (g2 & takeG)
        h3 = (h3 & keepH) | (g3 & takeG)
        h4 = (h4 & keepH) | (g4 & takeG & 0x3ffffff)
        g0 = 0; g1 = 0; g2 = 0; g3 = 0

        // h mod 2^128 as four 32-bit words, plus s.
        let w0 = (h0 | h1 << 26) & 0xffffffff
        let w1 = (h1 >> 6 | h2 << 20) & 0xffffffff
        let w2 = (h2 >> 12 | h3 << 14) & 0xffffffff
        let w3 = (h3 >> 18 | h4 << 8) & 0xffffffff
        var out = [UInt8](repeating: 0, count: 16)
        var f = w0 &+ UInt64(le32(k, 16))
        func put(_ v: UInt64, _ i: Int) {
            out[i] = UInt8(v & 0xff); out[i + 1] = UInt8(v >> 8 & 0xff)
            out[i + 2] = UInt8(v >> 16 & 0xff); out[i + 3] = UInt8(v >> 24 & 0xff)
        }
        put(f, 0)
        f = w1 &+ UInt64(le32(k, 20)) &+ (f >> 32); put(f, 4)
        f = w2 &+ UInt64(le32(k, 24)) &+ (f >> 32); put(f, 8)
        f = w3 &+ UInt64(le32(k, 28)) &+ (f >> 32); put(f, 12)
        return Data(out)
    }

    /// Whether `tag` is the tag of `message` under the one-time `key`.
    ///
    /// A key or tag of the wrong length is refused before anything is computed. So is an
    /// all-zero key: spent pad cells are zeroed, and Poly1305 with r = s = 0 gives the tag 0 for
    /// every message, so without this rule a cell whose "spent" mark was lost would accept
    /// anything (PADLINK.md §2). The comparison does not stop at the first difference.
    public static func verify(tag: Data, key: Data, message: Data) -> Bool {
        guard key.count == keyLength, tag.count == tagLength else { return false }
        guard !isAllZero(key) else { return false }
        return tagsMatch(Poly1305.tag(key: key, message: message), tag)
    }

    /// Compares two tags without stopping at the first difference.
    public static func tagsMatch(_ a: Data, _ b: Data) -> Bool {
        guard a.count == tagLength, b.count == tagLength else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    /// True when every byte is zero (also for no bytes at all). Looks at every byte.
    static func isAllZero(_ bytes: Data) -> Bool {
        var any: UInt8 = 0
        for byte in bytes { any |= byte }
        return any == 0
    }
}
