import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import EPTTCore

/// The session ratchet's state machine under loss, reordering, replays and hostile input
/// (PROTOCOL.md §5.3), ML-KEM-1024 pinned to an independent implementation's answers, and the
/// library's own refusal to seal content under classical keys.
final class RatchetTests: XCTestCase {
    let alice = LocalIdentity.generate()
    let bob = LocalIdentity.generate()

    // MARK: Helpers

    /// Two ends of one pairwise session, with the time under the test's control.
    struct Ends {
        var a: PairSession
        var b: PairSession
        let channel: ChannelID
    }

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func ends() throws -> Ends {
        let a = try Channel.direct(local: alice, peer: bob.publicIdentity, name: "b")
        let b = try Channel.direct(local: bob, peer: alice.publicIdentity, name: "a")
        XCTAssertEqual(a.id, b.id)
        return Ends(a: try XCTUnwrap(a.session), b: try XCTUnwrap(b.session), channel: a.id)
    }

    /// Bob's answer to an offer from alice.
    func answer(_ e: inout Ends, _ offer: PQOffer, now: Date) throws -> PairSession.OfferResult {
        try e.b.receive(offer: offer, channelID: e.channel, localID: bob.id, peerID: alice.id, now: now)
    }

    /// Alice takes an accept from bob.
    func complete(_ session: inout PairSession, _ accept: PQAccept, channel: ChannelID, now: Date) throws -> Bool {
        try session.receive(accept: accept, channelID: channel, localID: alice.id, peerID: bob.id, now: now)
    }

    func accept(_ result: PairSession.OfferResult, file: StaticString = #filePath, line: UInt = #line) throws -> PQAccept {
        guard case .reply(let data) = result else {
            XCTFail("offer ignored", file: file, line: line)
            throw EPTTCore.DecodingError.invalid("offer ignored")
        }
        return try PQAccept(decoding: data)
    }

    /// One whole rekey started by alice, confirmed to bob, at `now`.
    func rekey(_ e: inout Ends, now: Date) throws {
        let offer = try e.a.offer(now: now)
        let reply = try accept(try answer(&e, offer, now: now))
        XCTAssertTrue(try complete(&e.a, reply, channel: e.channel, now: now))
        e.b.peerUsed(epoch: e.a.sendEpoch)
    }

    /// The same, started by bob.
    func rekeyFromBob(_ e: inout Ends, now: Date) throws {
        let offer = try e.b.offer(now: now)
        guard case .reply(let data) = try e.a.receive(offer: offer, channelID: e.channel, localID: alice.id,
                                                       peerID: bob.id, now: now) else { return XCTFail("offer ignored") }
        XCTAssertTrue(try e.b.receive(accept: PQAccept(decoding: data), channelID: e.channel, localID: bob.id,
                                      peerID: alice.id, now: now))
        e.a.peerUsed(epoch: e.b.sendEpoch)
    }

    /// A session as its JSON, edited, and read back: how state written by another build (or a
    /// state that can no longer be reached through the API) is put in front of the code.
    func rewritten(_ session: PairSession, _ edit: (inout [String: Any]) throws -> Void) throws -> PairSession {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        try edit(&json)
        return try JSONDecoder().decode(PairSession.self, from: JSONSerialization.data(withJSONObject: json))
    }

    struct KAT {
        let seed, publicKeySHA256, publicKey, ciphertext, sharedSecret, tamperedSharedSecret: Data
        let tamperedIndex: Int
        let tamperedXor: UInt8

        var tamperedCiphertext: Data {
            var c = ciphertext
            c[c.startIndex + tamperedIndex] ^= tamperedXor
            return c
        }
    }

    func loadKAT() throws -> KAT {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "mlkem1024_kat", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func hex(_ key: String) throws -> Data { try XCTUnwrap(Data(hex: try XCTUnwrap(json[key] as? String)), key) }
        let xor = try hex("tampered_xor")
        XCTAssertEqual(xor.count, 1)
        return KAT(seed: try hex("seed"), publicKeySHA256: try hex("public_key_sha256"), publicKey: try hex("public_key"),
                   ciphertext: try hex("ciphertext"), sharedSecret: try hex("shared_secret"),
                   tamperedSharedSecret: try hex("tampered_shared_secret"),
                   tamperedIndex: try XCTUnwrap(json["tampered_index"] as? Int), tamperedXor: xor[xor.startIndex])
    }

    // MARK: ML-KEM-1024 known answers

    /// The backend in use (corecrypto on devices, BoringSSL here) gives the answers an unrelated
    /// implementation gave: same key from a seed, same secret from a ciphertext, and the same
    /// substitute secret when the ciphertext was changed.
    func testMLKEMMatchesAnIndependentImplementation() throws {
        let kat = try loadKAT()
        XCTAssertEqual(kat.seed.count, PQKEM.seedLength)
        XCTAssertEqual(kat.publicKey.count, PQKEM.publicKeyLength)
        XCTAssertEqual(kat.ciphertext.count, PQKEM.ciphertextLength)
        XCTAssertEqual(Primitives.sha256(kat.publicKey), kat.publicKeySHA256, "the fixture is self-consistent")

        let publicKey = try PQKEM.publicKey(seed: kat.seed)
        XCTAssertEqual(Primitives.sha256(publicKey), kat.publicKeySHA256)
        XCTAssertEqual(publicKey, kat.publicKey)
        XCTAssertEqual(try PQKEM.decapsulate(seed: kat.seed, ciphertext: kat.ciphertext), kat.sharedSecret)

        // Implicit rejection: a changed ciphertext is not an error, it is a different secret,
        // the one FIPS 203 derives from the seed and that ciphertext.
        XCTAssertEqual(kat.tamperedXor.nonzeroBitCount, 1, "one bit")
        XCTAssertEqual(try PQKEM.decapsulate(seed: kat.seed, ciphertext: kat.tamperedCiphertext),
                       kat.tamperedSharedSecret)
        XCTAssertNotEqual(kat.tamperedSharedSecret, kat.sharedSecret)

        // And the other direction: what this backend encapsulates to the fixture's key, the
        // fixture's seed opens.
        let fresh = try PQKEM.encapsulate(to: kat.publicKey)
        XCTAssertEqual(try PQKEM.decapsulate(seed: kat.seed, ciphertext: fresh.ciphertext), fresh.sharedSecret)
    }

    func testMLKEMSelfTestPasses() throws {
        XCTAssertTrue(PQKEM.selfTest())
        // The constants compiled into the app are the fixture, byte for byte.
        let kat = try loadKAT()
        XCTAssertEqual(Data(hex: PQKEMVector.seedHex), kat.seed)
        XCTAssertEqual(Data(hex: PQKEMVector.publicKeySHA256Hex), kat.publicKeySHA256)
        XCTAssertEqual(Data(base64Encoded: PQKEMVector.ciphertextBase64), kat.ciphertext)
        XCTAssertEqual(Data(hex: PQKEMVector.sharedSecretHex), kat.sharedSecret)
        XCTAssertEqual(Data(hex: PQKEMVector.tamperedSharedSecretHex), kat.tamperedSharedSecret)
        XCTAssertEqual(PQKEMVector.tamperedIndex, kat.tamperedIndex)
        XCTAssertEqual(PQKEMVector.tamperedXor, kat.tamperedXor)
    }

    func testMLKEMRefusesMalformedInput() throws {
        let kat = try loadKAT()
        for length in [0, 32, PQKEM.publicKeyLength - 1, PQKEM.publicKeyLength + 1] {
            XCTAssertThrowsError(try PQKEM.encapsulate(to: Data(repeating: 1, count: length)), "public key of \(length)")
        }
        for length in [0, PQKEM.ciphertextLength - 1, PQKEM.ciphertextLength + 1] {
            XCTAssertThrowsError(try PQKEM.decapsulate(seed: kat.seed, ciphertext: Data(repeating: 1, count: length)),
                                 "ciphertext of \(length)")
        }
        for length in [0, 32, PQKEM.seedLength - 1, PQKEM.seedLength + 1] {
            let seed = Data(repeating: 7, count: length)
            XCTAssertThrowsError(try PQKEM.decapsulate(seed: seed, ciphertext: kat.ciphertext), "seed of \(length)")
            XCTAssertThrowsError(try PQKEM.publicKey(seed: seed), "seed of \(length)")
        }

        // A public key is 1024 numbers below q = 3329, 12 bits each, then a 32-byte seed. All
        // 0xFF makes every number 4095: not a key (FIPS 203 §7.2).
        let allOnes = Data(repeating: 0xFF, count: PQKEM.publicKeyLength)
        XCTAssertFalse(PQKEM.hasReducedCoefficients(allOnes))
        XCTAssertThrowsError(try PQKEM.encapsulate(to: allOnes))
        // The smallest violation: one number set to exactly q in an otherwise genuine key.
        XCTAssertTrue(PQKEM.hasReducedCoefficients(kat.publicKey))
        var first = kat.publicKey, last = kat.publicKey
        first[0] = 0x01; first[1] = (first[1] & 0xF0) | 0x0D                 // 0xD01 = 3329, coefficient 0
        last[1534] = (last[1534] & 0x0F) | 0x10; last[1535] = 0xD0           // coefficient 1023
        for bad in [first, last] {
            XCTAssertFalse(PQKEM.hasReducedCoefficients(bad))
            XCTAssertThrowsError(try PQKEM.encapsulate(to: bad))
        }
    }

    // MARK: Hostile accepts

    /// Changing the ciphertext in transit gets no error and no agreement: the initiator moves to
    /// keys nobody else has, not to anything the tamperer picked.
    func testTamperedCiphertextLeavesDifferentKeys() throws {
        var e = try ends()
        let offer = try e.a.offer(now: t0)
        let genuine = try accept(try answer(&e, offer, now: t0))

        var tampered = genuine
        tampered.kemCiphertext[tampered.kemCiphertext.startIndex + 300] ^= 0x04
        var a1 = e.a
        XCTAssertTrue(try complete(&a1, tampered, channel: e.channel, now: t0), "implicit rejection: no error")
        XCTAssertEqual(a1.epoch, 1)
        XCTAssertNotEqual(a1.currentKeys.channelKey, e.b.currentKeys.channelKey)
        XCTAssertNotEqual(a1.currentKeys.burstSecret, e.b.currentKeys.burstSecret)

        // The same for the X25519 half: another valid point is another root.
        var moved = genuine
        moved.dhPublicKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        var a2 = e.a
        XCTAssertTrue(try complete(&a2, moved, channel: e.channel, now: t0))
        XCTAssertNotEqual(a2.currentKeys.channelKey, e.b.currentKeys.channelKey)
        XCTAssertNotEqual(a2.currentKeys.channelKey, a1.currentKeys.channelKey)

        // Untouched, it agrees.
        XCTAssertTrue(try complete(&e.a, genuine, channel: e.channel, now: t0))
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)
    }

    /// An accept whose X25519 value is a low-order point is refused, changes nothing, and the
    /// ML-KEM private key never gets to its ciphertext.
    func testLowOrderPointInAcceptIsRefusedBeforeDecapsulation() throws {
        var e = try ends()
        let offer = try e.a.offer(now: t0)
        let genuine = try accept(try answer(&e, offer, now: t0))
        let before = e.a
        let lowOrder = [Data(count: 32), Data([1]) + Data(count: 31)]
        for point in lowOrder {
            var bad = genuine
            bad.dhPublicKey = point
            XCTAssertThrowsError(try complete(&e.a, bad, channel: e.channel, now: t0))
            XCTAssertEqual(e.a, before, "nothing moved")
            XCTAssertTrue(e.a.hasPendingOffer)
            XCTAssertEqual(e.a.epoch, 0)

            // Which check refused it: paired with a ciphertext of the wrong length, the error is
            // still the X25519 one. Decapsulation, which would have complained about the length,
            // was never reached.
            bad.kemCiphertext = Data(count: 5)
            XCTAssertThrowsError(try complete(&e.a, bad, channel: e.channel, now: t0)) {
                XCTAssertNotEqual($0 as? EPTTCore.DecodingError, .invalid("ML-KEM ciphertext length"))
            }
            XCTAssertEqual(e.a, before)
        }
        // The real accept still completes afterwards.
        XCTAssertTrue(try complete(&e.a, genuine, channel: e.channel, now: t0))
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)
    }

    /// An accept that answers some other offer does nothing to the pending one.
    func testAcceptForAnotherOfferIsIgnored() throws {
        var e = try ends()
        let first = try e.a.offer(now: t0)
        var bobForFirst = e.b
        guard case .reply(let data) = try bobForFirst.receive(offer: first, channelID: e.channel, localID: bob.id,
                                                              peerID: alice.id, now: t0) else { return XCTFail("ignored") }
        let acceptForFirst = try PQAccept(decoding: data)
        // Alice gives up on the first offer and makes a second.
        let later = t0.addingTimeInterval(PairSession.offerLifetime + 60)
        e.a.expire(now: later)
        XCTAssertFalse(e.a.hasPendingOffer)
        let second = try e.a.offer(now: later)
        XCTAssertNotEqual(second.offerID, first.offerID)
        let before = e.a
        XCTAssertFalse(try complete(&e.a, acceptForFirst, channel: e.channel, now: later))
        XCTAssertEqual(e.a, before)
        // Nor does the right ciphertext under a made-up offer ID, or the right ID from another base.
        let acceptForSecond = try accept(try answer(&e, second, now: later))
        var renamed = acceptForSecond
        renamed.offerID = .random()
        XCTAssertFalse(try complete(&e.a, renamed, channel: e.channel, now: later))
        var rebased = acceptForSecond
        rebased.baseEpoch = 1
        XCTAssertFalse(try complete(&e.a, rebased, channel: e.channel, now: later))
        XCTAssertEqual(e.a, before)
        XCTAssertTrue(try complete(&e.a, acceptForSecond, channel: e.channel, now: later))
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)
    }

    // MARK: Re-sent accepts

    /// The same offer again, ten minutes on: the same answer with the time of the re-send, so
    /// the initiator's freshness check passes, and no second step forward.
    func testResentAcceptCarriesTheCurrentTime() throws {
        var e = try ends()
        let offer = try e.a.offer(now: t0)
        let first = try accept(try answer(&e, offer, now: t0))
        XCTAssertEqual(first.timestamp, currentTimestamp(t0))
        XCTAssertEqual(e.b.epoch, 1)
        let answered = e.b

        let later = t0.addingTimeInterval(600)
        let again = try e.a.offer(now: later)          // alice re-sends her pending offer
        XCTAssertEqual(again.offerID, offer.offerID)
        let second = try accept(try answer(&e, again, now: later))
        XCTAssertEqual(second.timestamp, currentTimestamp(later))
        XCTAssertEqual(second.offerID, first.offerID)
        XCTAssertEqual(second.baseEpoch, first.baseEpoch)
        XCTAssertEqual(second.kemCiphertext, first.kemCiphertext)
        XCTAssertEqual(second.dhPublicKey, first.dhPublicKey)
        // Byte for byte the first accept with only the timestamp replaced.
        var expected = first
        expected.timestamp = currentTimestamp(later)
        XCTAssertEqual(try answer(&e, again, now: later), .reply(expected.encoded))
        XCTAssertEqual(e.b, answered, "bob did not move again")
        XCTAssertEqual(e.b.epoch, 1)

        // On the wire: the first copy is too old for a live path by now, the re-sent one is not.
        let keys = try XCTUnwrap(e.b.channelKeys(channelID: e.channel, epoch: 0))
        var aliceChannel = try Channel.direct(local: alice, peer: bob.publicIdentity, name: "b")
        aliceChannel.apply(session: e.a)
        let channel = aliceChannel
        func deliver(_ accept: PQAccept) -> Result<InboundPacket, Error> {
            var processor = PacketProcessor(local: alice)
            var last: Result<InboundPacket, Error> = .failure(InboundError.incomplete)
            let parts = (try? PacketBuilder(local: bob).sealFragmented(.pqAccept, plaintext: accept.encoded, keys: keys)) ?? []
            for part in parts {
                last = Result { try processor.process(part, now: later, channelLookup: { _ in channel },
                                                      memberLookup: { _ in self.bob.publicIdentity }) }
            }
            return last
        }
        XCTAssertThrowsError(try deliver(first).get()) { XCTAssertEqual($0 as? InboundError, .staleTimestamp) }
        XCTAssertEqual(try deliver(second).get().message, .pqAccept(second))

        // And it completes to the keys bob already holds.
        XCTAssertTrue(try complete(&e.a, second, channel: e.channel, now: later))
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)
    }

    // MARK: Step-back ordering

    /// An unconfirmed responder undoes its answer only for an offer made after it. A late copy
    /// of an offer the initiator abandoned earlier is ignored, so it can't split a pair whose
    /// initiator has already completed.
    func testStepBackOnlyForANewerOffer() throws {
        var e = try ends()
        try rekey(&e, now: t0)                                            // both at epoch 1
        let t1 = t0.addingTimeInterval(3600)
        let x1 = try e.a.offer(now: t1)                                   // never answered
        let t2 = t1.addingTimeInterval(PairSession.offerLifetime + 60)
        e.a.expire(now: t2)
        let x2 = try e.a.offer(now: t2)
        XCTAssertNotEqual(x2.offerID, x1.offerID)
        XCTAssertEqual(x2.baseEpoch, x1.baseEpoch)
        let aliceBeforeCompleting = e.a

        let answeredAt = t2.addingTimeInterval(5)
        let acceptX2 = try accept(try answer(&e, x2, now: answeredAt))
        XCTAssertTrue(try complete(&e.a, acceptX2, channel: e.channel, now: answeredAt))
        XCTAssertEqual(e.b.epoch, 2)
        XCTAssertEqual(e.b.sendEpoch, 1, "bob has not heard alice under epoch 2 yet")
        let bobAfterX2 = e.b

        // The older offer turns up now (a relay record read late).
        XCTAssertLessThan(x1.timestamp, currentTimestamp(answeredAt))
        XCTAssertEqual(try answer(&e, x1, now: answeredAt.addingTimeInterval(5)), .ignore)
        XCTAssertEqual(e.b, bobAfterX2, "nothing undone")
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)

        // X2 again: the stored answer, not a new encapsulation.
        let acceptX2Again = try accept(try answer(&e, x2, now: answeredAt.addingTimeInterval(10)))
        XCTAssertEqual(acceptX2Again.kemCiphertext, acceptX2.kemCiphertext)
        XCTAssertEqual(acceptX2Again.dhPublicKey, acceptX2.dhPublicKey)
        XCTAssertEqual(e.b, bobAfterX2)
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)

        // Made at the very moment of the answer is not "after" it.
        var lost = aliceBeforeCompleting                                   // an alice who never got the accept
        let t3 = answeredAt.addingTimeInterval(PairSession.offerLifetime + 60)
        lost.expire(now: t3)
        let x3 = try lost.offer(now: t3)
        XCTAssertNotEqual(x3.offerID, x2.offerID)
        XCTAssertEqual(x3.baseEpoch, 1)
        var simultaneous = x3
        simultaneous.timestamp = currentTimestamp(answeredAt)
        XCTAssertEqual(try answer(&e, simultaneous, now: answeredAt), .ignore)
        XCTAssertEqual(e.b, bobAfterX2)

        // A genuinely newer offer from that base does step bob back, and the two converge.
        let acceptX3 = try accept(try answer(&e, x3, now: t3))
        XCTAssertNotEqual(acceptX3.kemCiphertext, acceptX2.kemCiphertext)
        XCTAssertTrue(try complete(&lost, acceptX3, channel: e.channel, now: t3))
        XCTAssertEqual(lost.epoch, 2)
        XCTAssertEqual(e.b.epoch, 2)
        XCTAssertEqual(lost.currentKeys, e.b.currentKeys)
        XCTAssertNotEqual(e.b.currentKeys.channelKey, bobAfterX2.currentKeys.channelKey)
        XCTAssertEqual(e.b.keys(forEpoch: 1)?.channelKey, bobAfterX2.keys(forEpoch: 1)?.channelKey)
    }

    /// Once the initiator has been heard under the new epoch there is nothing to step back to:
    /// an offer from the old base, however new, is ignored.
    func testOldBaseOfferAfterConfirmationCannotRollBack() throws {
        var e = try ends()
        try rekey(&e, now: t0)
        var abandoned = e.a                                               // alice's state before the next rekey
        try rekey(&e, now: t0.addingTimeInterval(60))                     // both at epoch 2, bob confirmed
        XCTAssertEqual(e.b.sendEpoch, 2)
        let before = e.b
        let muchLater = t0.addingTimeInterval(7200)
        let stale = try abandoned.offer(now: muchLater)                   // base epoch 1, brand new timestamp
        XCTAssertEqual(stale.baseEpoch, 1)
        XCTAssertEqual(try answer(&e, stale, now: muchLater), .ignore)
        XCTAssertEqual(e.b, before)
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)
    }

    /// An offer is answered only from the epoch the responder is at.
    func testOfferNamingAnotherEpochIsIgnored() throws {
        var e = try ends()
        try rekey(&e, now: t0)
        try rekey(&e, now: t0.addingTimeInterval(60))                     // both at epoch 2, confirmed
        let before = e.b
        var offer = try e.a.offer(now: t0.addingTimeInterval(120))
        XCTAssertEqual(offer.baseEpoch, 2)
        for wrong in [UInt16(0), 1, 3, 9, .max] {
            offer.baseEpoch = wrong
            offer.offerID = .random()
            XCTAssertEqual(try answer(&e, offer, now: t0.addingTimeInterval(120)), .ignore, "base \(wrong)")
            XCTAssertEqual(e.b, before)
        }
    }

    /// State saved by a build that did not record when an accept was made (or which epoch the
    /// peer was heard under) still loads, and behaves as that build did.
    func testStateFromAnOlderBuildStillLoads() throws {
        var e = try ends()
        try rekey(&e, now: t0)
        e.a.peerHeard(epoch: 1)
        let x1 = try e.a.offer(now: t0.addingTimeInterval(60))
        let t2 = t0.addingTimeInterval(PairSession.offerLifetime + 120)
        e.a.expire(now: t2)
        let x2 = try e.a.offer(now: t2)
        _ = try answer(&e, x2, now: t2)

        // What the newer build writes that the older one did not.
        var newKeys: Set<String> = []
        let stripped: (inout [String: Any]) throws -> Void = { json in
            if json.removeValue(forKey: "heardEpoch") != nil { newKeys.insert("heardEpoch") }
            if var last = json["lastAccept"] as? [String: Any] {
                if last.removeValue(forKey: "answeredAt") != nil { newKeys.insert("answeredAt") }
                if last.removeValue(forKey: "offerTimestamp") != nil { newKeys.insert("offerTimestamp") }
                json["lastAccept"] = last
            }
        }
        let oldAlice = try rewritten(e.a, stripped)
        XCTAssertEqual(newKeys, ["heardEpoch"])
        XCTAssertNil(oldAlice.heardEpoch)
        XCTAssertFalse(oldAlice.peerIsBehind)
        XCTAssertEqual(oldAlice.epoch, e.a.epoch)
        XCTAssertEqual(oldAlice.currentKeys, e.a.currentKeys)
        XCTAssertTrue(oldAlice.hasPendingOffer)

        var oldBob = try rewritten(e.b, stripped)
        XCTAssertEqual(newKeys, ["heardEpoch", "answeredAt", "offerTimestamp"])
        XCTAssertTrue(oldBob.hasAnswered(x2.offerID))
        // Nothing recorded about the answer, no ordering: the older offer is answered, as it
        // used to be.
        guard case .reply = try oldBob.receive(offer: x1, channelID: e.channel, localID: bob.id, peerID: alice.id,
                                               now: t2.addingTimeInterval(5)) else { return XCTFail("ignored") }
        XCTAssertTrue(oldBob.hasAnswered(x1.offerID))
        // Either of the two records alone is enough to ignore it, and so are both.
        for key in ["answeredAt", "offerTimestamp"] {
            var half = try rewritten(e.b) { json in
                var last = try XCTUnwrap(json["lastAccept"] as? [String: Any])
                XCTAssertNotNil(last.removeValue(forKey: key))
                json["lastAccept"] = last
            }
            XCTAssertEqual(try half.receive(offer: x1, channelID: e.channel, localID: bob.id, peerID: alice.id,
                                            now: t2.addingTimeInterval(5)), .ignore, "without \(key)")
        }
        XCTAssertEqual(try answer(&e, x1, now: t2.addingTimeInterval(5)), .ignore)
    }

    /// The two phones' clocks disagree (up to two minutes passes the freshness check). The order
    /// of two offers from the same phone is still told correctly, because both were stamped by
    /// that phone's clock.
    func testStepBackOrderHoldsWhenTheClocksDisagree() throws {
        var e = try ends()
        try rekey(&e, now: t0)                                            // both at epoch 1
        // Alice's clock runs 90 s ahead of bob's. Times below are alice's unless they say bob.
        let skew: TimeInterval = 90
        let t1 = t0.addingTimeInterval(3600)
        var x1 = try e.a.offer(now: t1)                                   // never answered
        let t2 = t1.addingTimeInterval(PairSession.offerLifetime + 60)
        x1.timestamp = currentTimestamp(t2.addingTimeInterval(-8))       // its last re-send, 8 s before it expired
        e.a.expire(now: t2)
        let x2 = try e.a.offer(now: t2)
        XCTAssertNotEqual(x2.offerID, x1.offerID)
        let bobAnswers = t2.addingTimeInterval(1 - skew)                  // a second later, on bob's clock
        let acceptX2 = try accept(try answer(&e, x2, now: bobAnswers))
        XCTAssertTrue(try complete(&e.a, acceptX2, channel: e.channel, now: t2.addingTimeInterval(2)))
        let bobAfterX2 = e.b

        // The abandoned offer's last copy arrives late. By bob's clock it was stamped after his
        // answer; by alice's own, before the offer he answered. It is ignored.
        XCTAssertGreaterThan(x1.timestamp, currentTimestamp(bobAnswers))
        XCTAssertLessThan(x1.timestamp, x2.timestamp)
        XCTAssertEqual(try answer(&e, x1, now: bobAnswers.addingTimeInterval(3)), .ignore)
        XCTAssertEqual(e.b, bobAfterX2, "nothing undone")
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)
        // Stamped exactly like the answered offer is not newer either.
        var twin = x1
        twin.timestamp = x2.timestamp
        XCTAssertEqual(try answer(&e, twin, now: bobAnswers.addingTimeInterval(3)), .ignore)
        XCTAssertEqual(e.b, bobAfterX2)

        // The other way round: bob's clock is the one ahead, and an alice who never got the
        // accept makes a new offer a day later. Held off by nothing: bob steps back for it.
        var f = try ends()
        try rekey(&f, now: t0)
        let y1 = try f.a.offer(now: t1)
        _ = try answer(&f, y1, now: t1.addingTimeInterval(skew))          // bob's clock; accept lost
        f.a.expire(now: t2)
        let y2 = try f.a.offer(now: t2)
        let acceptY2 = try accept(try answer(&f, y2, now: t2.addingTimeInterval(skew)))
        XCTAssertTrue(try complete(&f.a, acceptY2, channel: f.channel, now: t2))
        XCTAssertEqual(f.a.epoch, 2)
        XCTAssertEqual(f.a.currentKeys, f.b.currentKeys)

        // An alice who starts over within the skew (state lost seconds after bob answered) is
        // held off only until her clock passes bob's answer: her re-sends carry the time.
        var g = try ends()
        try rekey(&g, now: t0)
        let lostBefore = g.a
        let z1 = try g.a.offer(now: t1)
        _ = try answer(&g, z1, now: t1.addingTimeInterval(skew))          // bob's clock, 90 s ahead
        var again = lostBefore                                            // alice without her pending offer
        let z2 = try again.offer(now: t1.addingTimeInterval(10))
        XCTAssertNotEqual(z2.offerID, z1.offerID)
        XCTAssertEqual(try answer(&g, z2, now: t1.addingTimeInterval(10 + skew)), .ignore)
        let resent = try again.offer(now: t1.addingTimeInterval(skew + 1))
        XCTAssertEqual(resent.offerID, z2.offerID)
        let acceptZ2 = try accept(try answer(&g, resent, now: t1.addingTimeInterval(2 * skew + 1)))
        XCTAssertTrue(try complete(&again, acceptZ2, channel: g.channel, now: t1.addingTimeInterval(skew + 2)))
        XCTAssertEqual(again.currentKeys, g.b.currentKeys)
    }

    /// An offer that can't be answered (a public key that is not one) changes nothing, even when
    /// answering it would first have meant stepping back: the accept already sent still stands.
    func testOfferThatCannotBeAnsweredChangesNothing() throws {
        var e = try ends()
        try rekey(&e, now: t0)
        let t1 = t0.addingTimeInterval(3600)
        let x1 = try e.a.offer(now: t1)
        let acceptX1 = try accept(try answer(&e, x1, now: t1))           // bob at epoch 2, unconfirmed
        XCTAssertEqual(e.b.epoch, 2)
        let before = e.b

        // A newer offer from the same base, so bob would step back for it, with keys that fail.
        let later = t1.addingTimeInterval(600)
        var lost = e.a
        lost.expire(now: t1.addingTimeInterval(PairSession.offerLifetime + 60))
        var x2 = try lost.offer(now: later)
        XCTAssertNotEqual(x2.offerID, x1.offerID)
        let genuine = x2
        x2.kemPublicKey = Data(repeating: 0xFF, count: PQKEM.publicKeyLength)
        XCTAssertThrowsError(try answer(&e, x2, now: later))
        XCTAssertEqual(e.b, before, "not stepped back")
        x2 = genuine
        x2.dhPublicKey = Data(count: 32)                                  // a low-order point
        XCTAssertThrowsError(try answer(&e, x2, now: later))
        XCTAssertEqual(e.b, before)
        XCTAssertEqual(e.b.epoch, 2)
        XCTAssertNotNil(e.b.keys(forEpoch: 2))

        // The first accept is still the right answer to the first offer.
        let again = try accept(try answer(&e, x1, now: later))
        XCTAssertEqual(again.kemCiphertext, acceptX1.kemCiphertext)
        XCTAssertTrue(try complete(&e.a, again, channel: e.channel, now: later))
        XCTAssertEqual(e.a.currentKeys, e.b.currentKeys)

        // The same at the first exchange, with no step back involved.
        var f = try ends()
        var bad = try f.a.offer(now: t0)
        bad.kemPublicKey = Data(repeating: 0xFF, count: PQKEM.publicKeyLength)
        let fresh = f.b
        XCTAssertThrowsError(try answer(&f, bad, now: t0))
        XCTAssertEqual(f.b, fresh)
    }

    // MARK: The last epoch

    /// Epochs never wrap. At 65535 a session refuses to offer and refuses an accept, and does
    /// not crash on either.
    func testLastEpochRefusesToRekey() throws {
        let channel = ChannelID.random()
        let root = Data.random(count: 32)

        // One step before the end still works, for both sides.
        var a = PairSession.testing(root: root, epoch: .max - 1, channelID: channel, now: t0)
        var b = PairSession.testing(root: root, epoch: .max - 1, channelID: channel, now: t0)
        let offer = try a.offer(now: t0)
        let aliceWithPending = a
        guard case .reply(let data) = try b.receive(offer: offer, channelID: channel, localID: bob.id, peerID: alice.id,
                                                    now: t0) else { return XCTFail("ignored") }
        XCTAssertTrue(try a.receive(accept: PQAccept(decoding: data), channelID: channel, localID: alice.id,
                                    peerID: bob.id, now: t0))
        b.peerUsed(epoch: a.sendEpoch)
        XCTAssertEqual(a.epoch, .max)
        XCTAssertEqual(a.currentKeys, b.currentKeys)

        // At the end: no offer.
        for var session in [a, b, PairSession.testing(root: root, epoch: .max, channelID: channel, now: t0)] {
            let before = session
            XCTAssertThrowsError(try session.offer(now: t0)) {
                XCTAssertEqual($0 as? SessionError, .epochExhausted)
            }
            XCTAssertEqual(session, before)
            XCTAssertFalse(session.hasPendingOffer)
        }

        // No answer to an offer either (the responder's rule, as before).
        var fromTheEnd = offer
        fromTheEnd.baseEpoch = .max
        fromTheEnd.offerID = .random()
        XCTAssertEqual(try b.receive(offer: fromTheEnd, channelID: channel, localID: bob.id, peerID: alice.id, now: t0),
                       .ignore)

        // A pending offer made at 65535 can only come from state saved by a build without the
        // limit. An accept for it used to overflow the epoch counter and take the app down.
        var stuck = try rewritten(aliceWithPending) { json in
            json["epoch"] = 65535
            json["sendEpoch"] = 65535
            var pending = try XCTUnwrap(json["pending"] as? [String: Any])
            pending["baseEpoch"] = 65535
            json["pending"] = pending
            var epochs = try XCTUnwrap(json["epochs"] as? [[String: Any]])
            epochs[0]["epoch"] = 65535
            json["epochs"] = epochs
        }
        XCTAssertEqual(stuck.epoch, .max)
        XCTAssertTrue(stuck.hasPendingOffer)
        var accept = try PQAccept(decoding: data)
        accept.baseEpoch = .max
        let before = stuck
        XCTAssertFalse(try stuck.receive(accept: accept, channelID: channel, localID: alice.id, peerID: bob.id, now: t0))
        XCTAssertEqual(stuck, before)
        XCTAssertThrowsError(try stuck.offer(now: t0))
    }

    // MARK: The epoch the peer is still using

    func testHeardEpochIsKeptUntilThePeerMovesOn() throws {
        var e = try ends()
        XCTAssertNil(e.a.heardEpoch)
        XCTAssertFalse(e.a.peerIsBehind)
        try rekey(&e, now: t0)
        e.a.peerHeard(epoch: 1)
        XCTAssertEqual(e.a.heardEpoch, 1)
        XCTAssertFalse(e.a.peerIsBehind)

        // Alice completes another rekey; bob, as far as she can tell, is still on epoch 1.
        let t1 = t0.addingTimeInterval(3600)
        try rekey(&e, now: t1)
        XCTAssertEqual(e.a.sendEpoch, 2)
        XCTAssertTrue(e.a.peerIsBehind)

        // Epoch 1 outlives the retention…
        let dayLater = t1.addingTimeInterval(PairSession.retention + 60)
        e.a.expire(now: dayLater)
        XCTAssertNotNil(e.a.keys(forEpoch: 1), "the only epoch bob was heard under")
        XCTAssertNotNil(e.a.channelKeys(channelID: e.channel, epoch: 1))

        // …and the cap on retained epochs, through many more rekeys in quick succession.
        var now = dayLater
        for _ in 0..<(PairSession.maxRetained + 4) {
            now = now.addingTimeInterval(1)
            try rekey(&e, now: now)
        }
        e.a.expire(now: now)
        XCTAssertEqual(e.a.epochs.count, PairSession.maxRetained + 1, "the cap still holds")
        XCTAssertNotNil(e.a.keys(forEpoch: 0))
        XCTAssertNotNil(e.a.keys(forEpoch: 1))
        XCTAssertNotNil(e.a.keys(forEpoch: e.a.epoch))
        XCTAssertNil(e.a.keys(forEpoch: 2), "an epoch nobody needs went instead")
        XCTAssertTrue(e.a.peerIsBehind)
        // Bob never called peerHeard: nothing is pinned on his side beyond what was before.
        XCTAssertNil(e.b.heardEpoch)
        XCTAssertNil(e.b.keys(forEpoch: 1))

        // It only rises, and only to an epoch alice holds.
        e.a.peerHeard(epoch: 0)
        XCTAssertEqual(e.a.heardEpoch, 1)
        e.a.peerHeard(epoch: e.a.epoch + 7)
        XCTAssertEqual(e.a.heardEpoch, 1)
        e.a.peerHeard(epoch: 2)                                            // deleted above
        XCTAssertEqual(e.a.heardEpoch, 1)

        // Bob is heard under the current epoch: epoch 1 is released once its retention is over.
        let current = e.a.epoch
        e.a.peerHeard(epoch: current)
        XCTAssertEqual(e.a.heardEpoch, current)
        XCTAssertFalse(e.a.peerIsBehind)
        e.a.peerHeard(epoch: current - 1)
        XCTAssertEqual(e.a.heardEpoch, current, "never lowered")
        e.a.expire(now: now.addingTimeInterval(PairSession.retention + 60))
        XCTAssertNil(e.a.keys(forEpoch: 1))
        XCTAssertNotNil(e.a.keys(forEpoch: 0))
        XCTAssertNotNil(e.a.keys(forEpoch: current))

        // peerUsed is unchanged by all this: it still moves the send epoch, and nothing else.
        var responder = try ends()
        let offer = try responder.a.offer(now: t0)
        _ = try answer(&responder, offer, now: t0)
        XCTAssertEqual(responder.b.sendEpoch, 0)
        responder.b.peerUsed(epoch: 1)
        XCTAssertEqual(responder.b.sendEpoch, 1)
        XCTAssertNil(responder.b.heardEpoch)
    }

    /// A responder that has not been confirmed: the initiator's old epoch is what it was heard
    /// under, and stays while it is.
    func testHeardEpochSurvivesOnAnUnconfirmedResponder() throws {
        var e = try ends()
        try rekey(&e, now: t0)
        e.b.peerHeard(epoch: 1)
        let offer = try e.a.offer(now: t0.addingTimeInterval(60))
        _ = try answer(&e, offer, now: t0.addingTimeInterval(60))        // accept lost
        XCTAssertEqual(e.b.epoch, 2)
        XCTAssertEqual(e.b.sendEpoch, 1)
        XCTAssertFalse(e.b.peerIsBehind, "bob still sends under the epoch alice was heard under")
        e.b.expire(now: t0.addingTimeInterval(PairSession.retention * 3))
        XCTAssertNotNil(e.b.keys(forEpoch: 1))
        XCTAssertNotNil(e.b.keys(forEpoch: 2))

        // Stepping back for a newer offer keeps what was heard under the base…
        var lost = e.a
        let later = t0.addingTimeInterval(PairSession.offerLifetime + 120)
        lost.expire(now: later)
        let newer = try lost.offer(now: later)
        XCTAssertNotEqual(newer.offerID, offer.offerID)
        var kept = e.b
        guard case .reply = try kept.receive(offer: newer, channelID: e.channel, localID: bob.id, peerID: alice.id,
                                             now: later) else { return XCTFail("ignored") }
        XCTAssertEqual(kept.heardEpoch, 1)
        // …but not a mark on the epoch that was undone: its number now names other keys.
        var marked = e.b
        marked.peerHeard(epoch: 2)
        XCTAssertEqual(marked.heardEpoch, 2)
        guard case .reply = try marked.receive(offer: newer, channelID: e.channel, localID: bob.id, peerID: alice.id,
                                               now: later) else { return XCTFail("ignored") }
        XCTAssertEqual(marked.epoch, 2)
        XCTAssertNil(marked.heardEpoch)
        XCTAssertFalse(marked.peerIsBehind)
    }

    // MARK: Many rekeys

    /// Ten rekeys in a row, started by either side: the two stay in step and no key is ever
    /// derived twice.
    func testTenRekeysStayInStepWithDistinctKeys() throws {
        var e = try ends()
        var seen: Set<Data> = [e.a.currentKeys.channelKey, e.a.currentKeys.burstSecret]
        for i in 1...10 {
            let now = t0.addingTimeInterval(Double(i) * 60)
            if i.isMultiple(of: 3) { try rekeyFromBob(&e, now: now) } else { try rekey(&e, now: now) }
            XCTAssertEqual(e.a.epoch, UInt16(i))
            XCTAssertEqual(e.b.epoch, UInt16(i))
            XCTAssertEqual(e.a.sendEpoch, UInt16(i))
            XCTAssertEqual(e.b.sendEpoch, UInt16(i))
            XCTAssertEqual(e.a.currentKeys.channelKey, e.b.currentKeys.channelKey)
            XCTAssertEqual(e.a.currentKeys.burstSecret, e.b.currentKeys.burstSecret)
            XCTAssertEqual(e.a.sendingKeys(channelID: e.channel), e.b.sendingKeys(channelID: e.channel))
            seen.insert(e.a.currentKeys.channelKey)
            seen.insert(e.a.currentKeys.burstSecret)
        }
        XCTAssertEqual(seen.count, 22, "epoch 0's two keys and twenty new ones, all different")
    }

    // MARK: Sealing only under post-quantum keys

    func sealTarget(epoch: UInt16, keyID: UInt32) -> SealTarget {
        SealTarget(recipient: bob.senderID, prekeyID: keyID,
                   publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                   pairEpoch: epoch, pairSecret: .random(count: 32))
    }

    /// The library, not its callers, refuses to wrap a burst key under pair epoch 0 or to a
    /// static key.
    func testBurstEnvelopesAreNeverSealedClassically() throws {
        let channel = ChannelID.random(), burst = MessageID.random(), key = Data.random(count: 32)
        let good = sealTarget(epoch: 1, keyID: 5)
        XCTAssertEqual(try BurstKeying.makeEnvelopes(burstKey: key, channelID: channel, burstID: burst,
                                                     targets: [good]).envelopes.count, 1)
        let cases: [(SealTarget, SealingError)] = [
            (sealTarget(epoch: 0, keyID: 5), .classicalPairEpoch),
            (sealTarget(epoch: 1, keyID: 0), .staticKey),
            (sealTarget(epoch: 0, keyID: 0), .classicalPairEpoch),
        ]
        for (bad, expected) in cases {
            // On its own, and hidden among good ones: nothing is sealed for anyone.
            for targets in [[bad], [good, bad, good]] {
                XCTAssertThrowsError(try BurstKeying.makeEnvelopes(burstKey: key, channelID: channel, burstID: burst,
                                                                   targets: targets)) {
                    XCTAssertEqual($0 as? SealingError, expected)
                }
                XCTAssertThrowsError(try BurstKeying.makeEnvelopes(burstKey: key, ephemeral: .init(), channelID: channel,
                                                                   burstID: burst, targets: targets)) {
                    XCTAssertEqual($0 as? SealingError, expected)
                }
                XCTAssertThrowsError(try OutgoingBurst(identity: alice, channelID: channel, timestamp: currentTimestamp(),
                                                       targets: targets, codec: .opus, sampleRate: 48_000,
                                                       frameMilliseconds: 20)) {
                    XCTAssertEqual($0 as? SealingError, expected)
                }
            }
            // Call-alert text goes the same way.
            XCTAssertThrowsError(try CallAlert(name: "A", timestamp: currentTimestamp(), text: "hello")
                .encoded(sealingTextFor: bad, channelID: channel, messageID: burst)) {
                XCTAssertEqual($0 as? SealingError, expected)
            }
        }
    }

    /// What the guard stops a sender from making, a receiver refuses to open.
    func testReceiverRefusesClassicalEnvelopes() throws {
        let channel = ChannelID.random(), burst = MessageID.random(), key = Data.random(count: 32)
        let secret = Data.random(count: 32)
        var prekeys = PrekeyStore()
        prekeys.rotateIfNeeded()
        let prekey = try XCTUnwrap(try prekeys.current(signedBy: bob))
        func open(_ target: SealTarget) throws -> BurstKeying.Opened {
            let made = try BurstKeying.makeEnvelopesUncheckedForTesting(burstKey: key, ephemeral: .init(), channelID: channel,
                                                                        burstID: burst, targets: [target])
            return try BurstKeying.open(envelopes: made.envelopes, ephemeralPublicKey: made.ephemeralPublicKey,
                                        channelID: channel, burstID: burst, recipient: bob.senderID,
                                        sender: alice.publicIdentity, agreement: bob.keyAgreement(prekeys: { prekeys }),
                                        pairSecret: { _, _ in secret })
        }
        func target(epoch: UInt16, keyID: UInt32, publicKey: Data) -> SealTarget {
            SealTarget(recipient: bob.senderID, prekeyID: keyID, publicKey: publicKey, pairEpoch: epoch, pairSecret: secret)
        }
        XCTAssertEqual(try open(target(epoch: 3, keyID: prekey.id, publicKey: prekey.publicKey)).burstKey, key)
        for bad in [target(epoch: 0, keyID: prekey.id, publicKey: prekey.publicKey),
                    target(epoch: 3, keyID: 0, publicKey: bob.publicIdentity.keyAgreementPublicKey)] {
            XCTAssertThrowsError(try open(bad)) {
                XCTAssertEqual($0 as? EPTTCore.DecodingError, .invalid("envelope not post-quantum"))
            }
        }
    }

    /// A group key is never sealed under pair epoch 0. To the invitee's static key it may be,
    /// while they have published no prekey, as long as the pair secret is post-quantum.
    func testGroupInviteIsNeverSealedUnderEpochZero() throws {
        let aliceCard = try ContactCard(signing: alice, name: "Alice", timestamp: 1, reachability: .init())
        let bobCard = try ContactCard(signing: bob, name: "Bob", timestamp: 1, reachability: .init())
        let invite = GroupInvite(timestamp: currentTimestamp(), name: "Crew", keys: .newGroup(),
                                 memberCards: [aliceCard, bobCard])
        let messageID = MessageID.random(), secret = Data.random(count: 32)
        let agreement = bob.keyAgreement(prekeys: { PrekeyStore() })
        func epochKeys(_ e: UInt16) -> EpochKeys {
            EpochKeys(epoch: e, channelKey: .random(count: 32), burstSecret: secret, retired: nil)
        }
        func staticTarget(_ e: UInt16) throws -> SealTarget {
            try XCTUnwrap(SealTarget(identity: bob.publicIdentity, oneTimeKey: nil, prekey: nil, epoch: epochKeys(e),
                                     allowStatic: true))
        }

        let classical = try staticTarget(0)
        XCTAssertThrowsError(try invite.sealed(for: classical, messageID: messageID)) {
            XCTAssertEqual($0 as? SealingError, .classicalPairEpoch)
        }
        XCTAssertThrowsError(try InviteSealing.seal(Data([1, 2, 3]), ephemeral: .init(), messageID: messageID,
                                                    target: sealTarget(epoch: 0, keyID: 9))) {
            XCTAssertEqual($0 as? SealingError, .classicalPairEpoch)
        }
        // Built anyway, it is refused on arrival.
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let forced = try InviteSealing.sealUncheckedForTesting(Data([1, 2, 3]), ephemeral: ephemeral, messageID: messageID,
                                                              target: classical)
        XCTAssertThrowsError(try InviteSealing.open(forced, ephemeralPublicKey: ephemeral.publicKey.rawRepresentation,
                                                    messageID: messageID, recipient: bob.senderID,
                                                    sender: alice.publicIdentity, agreement: agreement,
                                                    pairSecret: { _, _ in secret })) {
            XCTAssertEqual($0 as? EPTTCore.DecodingError, .invalid("pair epoch"))
        }

        // The static key with a post-quantum pair secret: allowed, and it opens.
        let fallback = try staticTarget(1)
        XCTAssertEqual(fallback.prekeyID, 0)
        let sealed = try invite.sealed(for: fallback, messageID: messageID)
        XCTAssertEqual(try GroupInvite(decoding: sealed, messageID: messageID, recipient: bob.senderID,
                                       sender: alice.publicIdentity, agreement: agreement,
                                       pairSecret: { $1 == 1 ? secret : nil }), invite)
    }
}
