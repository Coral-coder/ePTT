import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Thin wrappers over CryptoKit (or swift-crypto on Linux) matching PROTOCOL.md's notation.
///
/// Protocol 2 uses a CNSA-aligned suite for everything that protects content (PROTOCOL.md §0):
/// AES-256-GCM, HKDF-SHA-384 and ML-KEM-1024 (hybrid with X25519). Identity IDs, safety
/// numbers and card signatures keep their protocol-1 definitions so existing pairings survive.
enum Primitives {
    static func sha256(_ parts: Data...) -> Data {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    static func sha384(_ parts: Data...) -> Data {
        var hasher = SHA384()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    /// HKDF-SHA-384.
    static func hkdf(ikm: Data, salt: Data, info: Data, length: Int = 32) -> Data {
        let key = HKDF<SHA384>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: length
        )
        return key.withUnsafeBytes { Data($0) }
    }

    /// AES-256-GCM. Returns ciphertext || 16-byte tag.
    static func aeadSeal(key: Data, nonce: Data, plaintext: Data, aad: Data) throws -> Data {
        precondition(key.count == 32, "AES-256 key")
        let box = try AES.GCM.seal(
            plaintext,
            using: SymmetricKey(data: key),
            nonce: try AES.GCM.Nonce(data: nonce),
            authenticating: aad
        )
        return box.ciphertext + box.tag
    }

    static func aeadOpen(key: Data, nonce: Data, ciphertextAndTag: Data, aad: Data) throws -> Data {
        guard ciphertextAndTag.count >= 16, key.count == 32 else { throw DecodingError.truncated }
        let box = try AES.GCM.SealedBox(
            nonce: try AES.GCM.Nonce(data: nonce),
            ciphertext: ciphertextAndTag.prefix(ciphertextAndTag.count - 16),
            tag: ciphertextAndTag.suffix(16)
        )
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    static func label(_ s: String) -> Data { Data(s.utf8) }

    /// Protocol-2 domain separation: every derivation label starts with this.
    static func v2(_ s: String) -> Data { Data(("NXTPTT/2 " + s).utf8) }
}

/// ML-KEM-1024 (FIPS 203), the post-quantum half of every key exchange in protocol 2.
public enum PQKEM {
    public static let publicKeyLength = 1568
    public static let ciphertextLength = 1568
    /// d ‖ z, the two 32-byte seeds a key pair is generated from.
    public static let seedLength = 64

    /// A fresh decapsulation key. Keep only `seed` (64 bytes); the private key is rebuilt from it.
    public static func generate() throws -> (seed: Data, publicKey: Data) {
        let key = try MLKEM1024.PrivateKey()
        return (key.seedRepresentation, key.publicKey.rawRepresentation)
    }

    /// The public key a seed stands for.
    public static func publicKey(seed: Data) throws -> Data {
        try privateKey(seed: seed).publicKey.rawRepresentation
    }

    /// Encapsulates to a peer's public key: (shared secret, ciphertext to send).
    public static func encapsulate(to publicKey: Data) throws -> (sharedSecret: Data, ciphertext: Data) {
        guard publicKey.count == publicKeyLength else { throw DecodingError.invalid("ML-KEM public key length") }
        guard hasReducedCoefficients(publicKey) else { throw DecodingError.invalid("ML-KEM public key not reduced") }
        let result = try MLKEM1024.PublicKey(rawRepresentation: publicKey).encapsulate()
        return (result.sharedSecret.withUnsafeBytes { Data($0) }, result.encapsulated)
    }

    public static func decapsulate(seed: Data, ciphertext: Data) throws -> Data {
        guard ciphertext.count == ciphertextLength else { throw DecodingError.invalid("ML-KEM ciphertext length") }
        return try privateKey(seed: seed).decapsulate(ciphertext).withUnsafeBytes { Data($0) }
    }

    private static func privateKey(seed: Data) throws -> MLKEM1024.PrivateKey {
        guard seed.count == seedLength else { throw DecodingError.invalid("ML-KEM seed length") }
        return try MLKEM1024.PrivateKey(seedRepresentation: seed, publicKey: nil)
    }

    /// The FIPS 203 §7.2 check on a received public key: its first 1536 bytes are 1024 numbers
    /// of 12 bits each, and every one must be below q = 3329. The backends are expected to check
    /// this themselves; it is repeated here so that refusing such a key does not rest on either
    /// of them. (The key is public: nothing here needs to run in constant time.)
    static func hasReducedCoefficients(_ publicKey: Data) -> Bool {
        guard publicKey.count == publicKeyLength else { return false }
        let b = [UInt8](publicKey.prefix(1536))
        for i in stride(from: 0, to: b.count, by: 3) {
            let low = UInt16(b[i]) | (UInt16(b[i + 1] & 0x0F) << 8)
            let high = UInt16(b[i + 1] >> 4) | (UInt16(b[i + 2]) << 4)
            if low >= 3329 || high >= 3329 { return false }
        }
        return true
    }

    /// A known-answer test of the ML-KEM-1024 the app is actually running, against a vector from
    /// an independent implementation (`PQKEMVector`): the public key a fixed seed produces, the
    /// secret a fixed ciphertext decapsulates to, and the secret FIPS 203 prescribes when that
    /// ciphertext has one bit flipped (implicit rejection). One key rebuild and two
    /// decapsulations: cheap enough for every launch. False on any mismatch or error; never traps.
    public static func selfTest() -> Bool {
        guard let seed = Data(hex: PQKEMVector.seedHex), seed.count == seedLength,
              let publicKeyHash = Data(hex: PQKEMVector.publicKeySHA256Hex),
              let secret = Data(hex: PQKEMVector.sharedSecretHex),
              let tamperedSecret = Data(hex: PQKEMVector.tamperedSharedSecretHex),
              let ciphertext = Data(base64Encoded: PQKEMVector.ciphertextBase64),
              ciphertext.count == ciphertextLength, PQKEMVector.tamperedIndex < ciphertext.count,
              let key = try? privateKey(seed: seed) else { return false }
        guard Primitives.sha256(key.publicKey.rawRepresentation) == publicKeyHash else { return false }
        guard let opened = try? key.decapsulate(ciphertext), opened.withUnsafeBytes({ Data($0) }) == secret else {
            return false
        }
        var tampered = ciphertext
        tampered[tampered.startIndex + PQKEMVector.tamperedIndex] ^= PQKEMVector.tamperedXor
        guard let rejected = try? key.decapsulate(tampered),
              rejected.withUnsafeBytes({ Data($0) }) == tamperedSecret else { return false }
        return tamperedSecret != secret
    }
}
