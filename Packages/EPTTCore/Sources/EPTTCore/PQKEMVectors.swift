import Foundation

// A known answer for ML-KEM-1024 from an implementation that shares no code with the ones this
// app runs on (CryptoKit's corecrypto on devices, BoringSSL through swift-crypto on Linux):
// kyber-py 1.2.0, pure Python, FIPS 203. `PQKEM.selfTest()` checks the running backend against it
// at launch; the tests check every field of Tests/EPTTCoreTests/Fixtures/mlkem1024_kat.json, which
// holds the same vector with the full public key.

enum PQKEMVector {
    /// The 64-byte key seed (d ‖ z).
    static let seedHex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f" +
        "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f"
    /// SHA-256 of the 1568-byte public key that seed must produce.
    static let publicKeySHA256Hex = "c7b8fa0aa471d5ae18922d6ccad5b31e1d84f92ae723abfd13747018740a8530"
    /// A ciphertext made for that public key, and the shared secret it must decapsulate to.
    static let sharedSecretHex = "f64fab54e0b56ccc058bf30d5d5d9dc2023e266432bf4e8009fbbaf3c8602331"
    /// The same ciphertext with one byte changed must decapsulate, without an error, to this
    /// other secret (FIPS 203 implicit rejection: derived from the seed's z and the ciphertext).
    static let tamperedIndex = 777
    static let tamperedXor: UInt8 = 0x10
    static let tamperedSharedSecretHex = "4e1571febc6461364e4f4e1939d90dcff0b615f5f3505fdd51665c822ec7b90e"
    /// The 1568-byte ciphertext, base64.
    static let ciphertextBase64 =
        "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"
}
