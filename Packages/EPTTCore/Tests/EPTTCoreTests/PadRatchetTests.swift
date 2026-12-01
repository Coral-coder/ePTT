import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import EPTTCore

/// Padlink in the session ratchet (PADLINK.md §7): a key exchange that also consumes a link
/// cell of the two phones' one-time pad. Both phones here hold real pad books made from the
/// same random blocks, and the tests play the app's part around the session: look a cell up,
/// hand it in, and spend it in the book once the session has moved.
final class PadRatchetTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let hour: TimeInterval = 3600

    // MARK: Helpers

    /// One phone: its session with the other, its pad book, and whether it treats the pad as
    /// established. The methods do what the app does around the session (§6.2, §6.3).
    struct Phone {
        let identity: LocalIdentity
        var me: IdentityID { identity.id }
        let peer: IdentityID
        let channel: ChannelID
        var session: PairSession
        var book: PadBook
        var established = false

        /// Reserve a link cell for an offer ID of our choosing, then ask the session for the offer.
        mutating func padOffer(now: Date) throws -> PQOffer {
            let id = MessageID.random()
            let cell = try XCTUnwrap(book.reserveLinkCell(for: id), "no link cell left to take")
            return try session.padOffer(offerID: id, cell: cell, channelID: channel, localID: me, peerID: peer, now: now)
        }

        /// Look the peer's cell up (changing nothing), let the session decide, and only after a
        /// reply spend the cell the stored accept names. Then the tidy-up.
        mutating func receive(_ offer: PQOffer, now: Date) throws -> PairSession.OfferResult {
            let cell = offer.padRef.flatMap { book.peerLinkCell($0) }
            let result = try session.receive(offer: offer, channelID: channel, localID: me, peerID: peer,
                                             padCell: cell, established: established, now: now)
            if case .reply = result {
                if let ref = session.answeredPadRef { book.spendPeerLinkCell(ref) }
                tidy()
            }
            return result
        }

        /// Hand in the cell reserved for our pending offer; once the accept completed, spend it.
        mutating func complete(_ accept: PQAccept, now: Date) throws -> Bool {
            let cell = session.pendingOfferID.flatMap { book.reservedLinkCell(for: $0) }
            let done = try session.receive(accept: accept, channelID: channel, localID: me, peerID: peer,
                                           padCell: cell, established: established, now: now)
            if done { tidy() }
            return done
        }

        /// §6.3: a reserved cell whose offer the session no longer holds is zeroed and spent.
        mutating func tidy() {
            if let held = book.reservation, held.offerID != session.pendingOfferID {
                book.spendReserved(offerID: held.offerID)
            }
        }
    }

    struct Pair {
        var low: Phone
        var high: Phone
        var channel: ChannelID { low.channel }
    }

    /// Two phones at epoch 0 whose books hold the same send-usable blocks. Blocks 0 and 2 are
    /// link blocks: four link cells for each phone.
    func pair(blocks: [UInt16] = [0, 1, 2, 3]) throws -> Pair {
        let x = LocalIdentity.generate(), y = LocalIdentity.generate()
        let (lo, hi) = x.id < y.id ? (x, y) : (y, x)
        let a = try Channel.direct(local: lo, peer: hi.publicIdentity, name: "high")
        let b = try Channel.direct(local: hi, peer: lo.publicIdentity, name: "low")
        XCTAssertEqual(a.id, b.id)
        var lowBook = PadBook(localIsLow: PadBook.isLow(local: lo.id, peer: hi.id), marker: Data("install".utf8))
        var highBook = PadBook(localIsLow: PadBook.isLow(local: hi.id, peer: lo.id), marker: Data("install".utf8))
        XCTAssertTrue(lowBook.localIsLow)
        XCTAssertFalse(highBook.localIsLow)
        for index in blocks {
            let bytes = Data.random(count: PadGeometry.blockLength)
            XCTAssertTrue(lowBook.store(block: index, bytes: bytes))
            XCTAssertTrue(highBook.store(block: index, bytes: bytes))
            XCTAssertTrue(lowBook.markSendUsable(index))
            XCTAssertTrue(highBook.markSendUsable(index))
        }
        return Pair(low: Phone(identity: lo, peer: hi.id, channel: a.id, session: try XCTUnwrap(a.session), book: lowBook),
                    high: Phone(identity: hi, peer: lo.id, channel: b.id, session: try XCTUnwrap(b.session), book: highBook))
    }

    func ref(_ block: UInt16, _ cell: UInt8) -> PadRef { PadRef(block: block, cell: cell)! }

    func accept(_ result: PairSession.OfferResult, file: StaticString = #filePath, line: UInt = #line) throws -> PQAccept {
        guard case .reply(let data) = result else {
            XCTFail("offer ignored", file: file, line: line)
            throw EPTTCore.DecodingError.invalid("offer ignored")
        }
        return try PQAccept(decoding: data)
    }

    /// A whole pad-mixed exchange started by `i`, confirmed to `r`.
    func padMix(_ i: inout Phone, _ r: inout Phone, now: Date, file: StaticString = #filePath, line: UInt = #line) throws {
        let offer = try i.padOffer(now: now)
        let reply = try accept(try r.receive(offer, now: now), file: file, line: line)
        XCTAssertTrue(try i.complete(reply, now: now), file: file, line: line)
        r.session.peerUsed(epoch: i.session.sendEpoch)
    }

    /// A whole ordinary (protocol 2) rekey started by `i`, confirmed to `r`.
    func rekey(_ i: inout Phone, _ r: inout Phone, now: Date, file: StaticString = #filePath, line: UInt = #line) throws {
        let offer = try i.session.offer(now: now)
        XCTAssertNil(offer.padRef, file: file, line: line)
        let reply = try accept(try r.receive(offer, now: now), file: file, line: line)
        XCTAssertTrue(try i.complete(reply, now: now), file: file, line: line)
        r.session.peerUsed(epoch: i.session.sendEpoch)
    }

    /// The session exactly as it would be written to disk.
    func json(_ session: PairSession) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(session)
    }

    func object(_ session: PairSession) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try json(session)) as? [String: Any])
    }

    func base64(_ d: [String: Any], _ key: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(d[key] as? String, "missing \(key)")))
    }

    /// The session's current root, read from its saved state.
    func root(_ session: PairSession) throws -> Data { try base64(try object(session), "root") }

    func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

    struct Roots {
        /// HKDF over transcript', before the mask.
        let unmasked: Data
        /// §7.1 step 4: `unmasked XOR mask`.
        let padded: Data
        /// What protocol 2 would have derived from the same exchange.
        let plain: Data
    }

    /// What §7.1 step 4 says the new root is, worked out from the definitions alone and not
    /// through the session: the initiator's one-time private keys and old root (read from its
    /// saved state before it completes), the accept, and the cell's mask.
    func roots(initiatorBefore: PairSession, accept: PQAccept, ids: (IdentityID, IdentityID), ref: PadRef,
               mask: Data) throws -> Roots {
        let state = try object(initiatorBefore)
        let pending = try XCTUnwrap(state["pending"] as? [String: Any])
        let kemSecret = try PQKEM.decapsulate(seed: try base64(pending, "kemSeed"), ciphertext: accept.kemCiphertext)
        let dh = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: try base64(pending, "dhSeed"))
        let dhSecret = try Primitives.x25519(privateKey: dh, publicKey: accept.dhPublicKey)
        let (lo, hi) = ids.0 < ids.1 ? (ids.0, ids.1) : (ids.1, ids.0)
        var body = lo.bytes + hi.bytes + accept.offerID.bytes + Data.be(accept.baseEpoch)
        body += try base64(pending, "kemPublicKey") + dh.publicKey.rawRepresentation
        body += accept.kemCiphertext + accept.dhPublicKey
        let oldRoot = try base64(state, "root")
        func derive(_ transcript: Data) -> Data {
            Primitives.hkdf(ikm: kemSecret + dhSecret, salt: oldRoot, info: Data("NXTPTT/2 ratchet".utf8) + transcript)
        }
        let unmasked = derive(Primitives.sha384(Data("NXTPTT/2 pad-transcript".utf8) + body + ref.encoded))
        XCTAssertEqual(mask.count, 32)
        return Roots(unmasked: unmasked, padded: xor(unmasked, mask),
                     plain: derive(Primitives.sha384(Data("NXTPTT/2 transcript".utf8) + body)))
    }

    /// The tag an offer would carry if its sender had put these values under it.
    func offerTag(_ offer: PQOffer, key: Data, channel: ChannelID, initiator: IdentityID, responder: IdentityID,
                  offerID: MessageID? = nil, baseEpoch: UInt16? = nil, ref: PadRef) -> Data {
        Poly1305.tag(key: key, message: PadMAC.offerInput(
            channelID: channel, initiatorID: initiator, responderID: responder, offerID: offerID ?? offer.offerID,
            baseEpoch: baseEpoch ?? offer.baseEpoch, kemPublicKey: offer.kemPublicKey, dhPublicKey: offer.dhPublicKey,
            padRef: ref)!)
    }

    func acceptTag(_ accept: PQAccept, key: Data, channel: ChannelID, initiator: IdentityID, responder: IdentityID,
                   ref: PadRef) -> Data {
        Poly1305.tag(key: key, message: PadMAC.acceptInput(
            channelID: channel, initiatorID: initiator, responderID: responder, offerID: accept.offerID,
            baseEpoch: accept.baseEpoch, kemCiphertext: accept.kemCiphertext, dhPublicKey: accept.dhPublicKey,
            padRef: ref)!)
    }

    /// The offer is ignored whatever cell goes with it, and neither the session (byte for byte
    /// as it would be saved) nor the book has changed.
    func assertIgnored(_ phone: inout Phone, _ offer: PQOffer, cell: PadLinkCell?, established: Bool = false, now: Date,
                       _ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try json(phone.session), book = phone.book
        let result = try phone.session.receive(offer: offer, channelID: phone.channel, localID: phone.me,
                                               peerID: phone.peer, padCell: cell, established: established, now: now)
        XCTAssertEqual(result, .ignore, what, file: file, line: line)
        XCTAssertEqual(try json(phone.session), before, "session changed: \(what)", file: file, line: line)
        XCTAssertEqual(phone.book, book, file: file, line: line)
    }

    /// The accept is refused (false, no error), and the session is byte for byte what it was.
    func assertRefused(_ phone: inout Phone, _ accept: PQAccept, cell: PadLinkCell?, established: Bool = false, now: Date,
                       _ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try json(phone.session)
        XCTAssertFalse(try phone.session.receive(accept: accept, channelID: phone.channel, localID: phone.me,
                                                 peerID: phone.peer, padCell: cell, established: established, now: now),
                       what, file: file, line: line)
        XCTAssertEqual(try json(phone.session), before, "session changed: \(what)", file: file, line: line)
        XCTAssertTrue(phone.session.hasPendingOffer, file: file, line: line)
    }

    /// Whether any eight consecutive bytes of `secret` occur in the session as it would be
    /// saved: raw inside any base64 string of the JSON, or as hex or base64 text of the whole.
    func leaks(_ secret: Data, in session: PairSession) throws -> Bool {
        let data = try json(session)
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        if text.contains(secret.hex) || text.contains(secret.base64EncodedString()) { return true }
        var blobs: [Data] = []
        func walk(_ value: Any) {
            if let s = value as? String, let d = Data(base64Encoded: s) { blobs.append(d) }
            if let a = value as? [Any] { a.forEach(walk) }
            if let d = value as? [String: Any] { d.values.forEach(walk) }
        }
        walk(try JSONSerialization.jsonObject(with: data))
        let bytes = [UInt8](secret)
        for start in 0 ... bytes.count - 8 {
            let window = Data(bytes[start ..< start + 8])
            if blobs.contains(where: { $0.range(of: window) != nil }) || text.contains(window.hex) { return true }
        }
        return false
    }

    /// A message's TLV records with some removed, replaced or added: what the wire could carry
    /// that the package itself never writes.
    func records(_ encoded: Data, _ edit: (inout [TLVRecord]) -> Void) throws -> Data {
        var all = try TLV.decode(encoded)
        edit(&all)
        return TLV.encode(all)
    }

    // MARK: The exchange

    /// A restart-shaped exchange from epoch 0, started by the low phone: both ends reach the
    /// same keys, the root is the HKDF output XOR the cell's mask, and each side knows when it
    /// is pad-seeded.
    func testPadMixedExchangeFromEpochZero() throws {
        var p = try pair()
        for session in [p.low.session, p.high.session] {
            XCTAssertNil(session.padEpoch, "a new session has mixed no pad")
            XCTAssertFalse(session.isPadSeeded)
            XCTAssertNil(session.pendingOfferID)
            XCTAssertNil(session.answeredOfferID)
        }

        let offer = try p.low.padOffer(now: t0)
        XCTAssertEqual(offer.baseEpoch, 0)
        XCTAssertEqual(offer.timestamp, currentTimestamp(t0))
        XCTAssertEqual(offer.padRef, ref(0, 0), "the lowest link cell of the low phone's half")
        XCTAssertEqual(p.low.session.pendingOfferID, offer.offerID)
        XCTAssertEqual(p.low.session.pendingOfferBaseEpoch, 0)
        XCTAssertEqual(p.low.session.pendingPadRef, ref(0, 0))
        XCTAssertTrue(p.low.session.hasPendingPadOffer)
        XCTAssertEqual(p.low.book.reservation, PadReservation(offerID: offer.offerID, ref: ref(0, 0)))
        // The tag is the one §7.1 defines: the cell's offer key over M_offer, initiator first.
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: offer.offerID))
        XCTAssertEqual(offer.padTag, offerTag(offer, key: cell.offerKey, channel: p.channel, initiator: p.low.me,
                                              responder: p.high.me, ref: ref(0, 0)))
        XCTAssertFalse(p.low.session.isPadSeeded, "offering mixes nothing")
        XCTAssertNil(p.low.session.padEpoch)
        let initiatorBefore = p.low.session

        // Across the wire and back into a message.
        let reply = try accept(try p.high.receive(try PQOffer(decoding: offer.encoded), now: t0))
        XCTAssertEqual(reply.offerID, offer.offerID)
        XCTAssertEqual(reply.padRef, ref(0, 0), "the accept repeats the offer's reference")
        XCTAssertEqual(reply.padTag, acceptTag(reply, key: cell.acceptKey, channel: p.channel, initiator: p.low.me,
                                               responder: p.high.me, ref: ref(0, 0)))
        // The responder is on the pad-mixed epoch but does not seal with it yet.
        XCTAssertEqual(p.high.session.epoch, 1)
        XCTAssertEqual(p.high.session.sendEpoch, 0)
        XCTAssertEqual(p.high.session.padEpoch, 1)
        XCTAssertFalse(p.high.session.isPadSeeded, "not before the initiator confirmed")
        XCTAssertEqual(p.high.session.answeredOfferID, offer.offerID)
        XCTAssertEqual(p.high.session.answeredPadRef, ref(0, 0))
        XCTAssertNil(p.high.book.peerLinkCell(ref(0, 0)), "the app spent the cell after the session moved")

        XCTAssertTrue(try p.low.complete(try PQAccept(decoding: reply.encoded), now: t0))
        XCTAssertEqual(p.low.session.epoch, 1)
        XCTAssertEqual(p.low.session.sendEpoch, 1)
        XCTAssertEqual(p.low.session.padEpoch, 1)
        XCTAssertTrue(p.low.session.isPadSeeded, "the initiator is, the moment the accept verified")
        XCTAssertFalse(p.low.session.hasPendingOffer)
        XCTAssertNil(p.low.book.reservation)
        XCTAssertNil(p.low.book.reservedLinkCell(for: offer.offerID), "zeroed once the accept verified")
        XCTAssertEqual(p.low.session.currentKeys.channelKey, p.high.session.currentKeys.channelKey)
        XCTAssertEqual(p.low.session.currentKeys.burstSecret, p.high.session.currentKeys.burstSecret)

        // The root on both phones is what the specification says, and not what protocol 2 or the
        // unmasked derivation would have given.
        let want = try roots(initiatorBefore: initiatorBefore, accept: reply, ids: (p.low.me, p.high.me), ref: ref(0, 0),
                             mask: cell.mask)
        XCTAssertEqual(try root(p.low.session), want.padded)
        XCTAssertEqual(try root(p.high.session), want.padded)
        XCTAssertNotEqual(want.padded, want.unmasked)
        XCTAssertNotEqual(want.padded, want.plain)
        XCTAssertEqual(p.low.session.currentKeys, EpochKeys.derive(root: want.padded, epoch: 1, channelID: p.channel))
        XCTAssertNotEqual(p.low.session.currentKeys, EpochKeys.derive(root: want.unmasked, epoch: 1, channelID: p.channel))

        // The responder becomes pad-seeded when the initiator is heard under the new epoch, not
        // under the old one.
        p.high.session.peerUsed(epoch: 0)
        XCTAssertFalse(p.high.session.isPadSeeded)
        p.high.session.peerUsed(epoch: 1)
        XCTAssertEqual(p.high.session.sendEpoch, 1)
        XCTAssertTrue(p.high.session.isPadSeeded)
        XCTAssertEqual(p.low.session.sendingKeys(channelID: p.channel), p.high.session.sendingKeys(channelID: p.channel))
    }

    /// The first mix of a link that already runs: from epoch 3, started by the high phone, with
    /// a cell of the high phone's half.
    func testPadMixedExchangeFromALaterEpoch() throws {
        var p = try pair()
        for i in 1...3 { try rekey(&p.low, &p.high, now: t0.addingTimeInterval(Double(i) * 60)) }
        XCTAssertEqual(p.high.session.epoch, 3)
        XCTAssertFalse(p.low.session.isPadSeeded)
        XCTAssertFalse(p.high.session.isPadSeeded)
        XCTAssertNil(p.high.session.padEpoch, "ordinary rekeys mix no pad")

        let now = t0.addingTimeInterval(hour)
        let offer = try p.high.padOffer(now: now)
        XCTAssertEqual(offer.baseEpoch, 3)
        XCTAssertEqual(offer.padRef, ref(0, 0), "cell 0 of block 0, in the HIGH phone's half this time")
        let cell = try XCTUnwrap(p.high.book.reservedLinkCell(for: offer.offerID))
        XCTAssertNotEqual(cell.mask, try XCTUnwrap(p.high.book.peerLinkCell(ref(0, 0))).mask,
                          "the same reference names other bytes in the low phone's half")
        XCTAssertEqual(offer.padTag, offerTag(offer, key: cell.offerKey, channel: p.channel, initiator: p.high.me,
                                              responder: p.low.me, ref: ref(0, 0)))
        let initiatorBefore = p.high.session

        let reply = try accept(try p.low.receive(offer, now: now))
        XCTAssertEqual(reply.padRef, ref(0, 0))
        XCTAssertEqual(reply.padTag, acceptTag(reply, key: cell.acceptKey, channel: p.channel, initiator: p.high.me,
                                               responder: p.low.me, ref: ref(0, 0)))
        XCTAssertEqual(p.low.session.epoch, 4)
        XCTAssertEqual(p.low.session.sendEpoch, 3)
        XCTAssertEqual(p.low.session.padEpoch, 4)
        XCTAssertFalse(p.low.session.isPadSeeded)
        XCTAssertTrue(try p.high.complete(reply, now: now))
        XCTAssertEqual(p.high.session.padEpoch, 4)
        XCTAssertTrue(p.high.session.isPadSeeded)
        p.low.session.peerUsed(epoch: 3)
        XCTAssertFalse(p.low.session.isPadSeeded, "hearing them under the old epoch confirms nothing")
        p.low.session.peerUsed(epoch: 4)
        XCTAssertTrue(p.low.session.isPadSeeded)

        let want = try roots(initiatorBefore: initiatorBefore, accept: reply, ids: (p.high.me, p.low.me), ref: ref(0, 0),
                             mask: cell.mask)
        XCTAssertEqual(try root(p.high.session), want.padded)
        XCTAssertEqual(try root(p.low.session), want.padded)
        XCTAssertNotEqual(want.padded, want.unmasked)
        XCTAssertNotEqual(want.padded, want.plain)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        // Earlier epochs are what they were: the pad changes nothing behind it.
        XCTAssertEqual(p.low.session.keys(forEpoch: 3)?.channelKey, initiatorBefore.keys(forEpoch: 3)?.channelKey)
        // Each phone used up one cell of the HIGH half; the low phone's own cells are untouched.
        XCTAssertEqual(p.high.book.counts.freshLinkCells, 3)
        XCTAssertEqual(p.low.book.counts.freshLinkCells, 4)
        XCTAssertNil(p.low.book.peerLinkCell(ref(0, 0)))
        XCTAssertNotNil(p.low.book.peerLinkCell(ref(0, 1)))
    }

    /// The mask is XORed in, and nothing else is done with it: completing the same accept with a
    /// cell that differs only in its mask moves the root by exactly the difference.
    func testTheMaskIsXoredIntoTheRoot() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let reply = try accept(try p.high.receive(offer, now: t0))
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: offer.offerID))
        var delta = Data(count: 32)
        delta[0] = 0x80; delta[17] = 0x01; delta[31] = 0xff
        let other = try XCTUnwrap(PadLinkCell(ref: cell.ref, bytes: [UInt8](xor(cell.mask, delta) + cell.offerKey + cell.acceptKey)))

        var genuine = p.low.session, moved = p.low.session
        XCTAssertTrue(try genuine.receive(accept: reply, channelID: p.channel, localID: p.low.me, peerID: p.high.me,
                                          padCell: cell, now: t0))
        XCTAssertTrue(try moved.receive(accept: reply, channelID: p.channel, localID: p.low.me, peerID: p.high.me,
                                        padCell: other, now: t0))
        XCTAssertEqual(xor(try root(genuine), try root(moved)), delta)
        XCTAssertEqual(try root(genuine), try root(p.high.session))
        XCTAssertNotEqual(moved.currentKeys.channelKey, p.high.session.currentKeys.channelKey)
    }

    /// Ten ordinary rekeys after a pad mix, started by either side, between two phones that
    /// both treat the pad as established: every one is answered, the two stay in step, and the
    /// link stays pad-seeded without another cell.
    func testOrdinaryRekeysAfterAPadMixStayPadSeeded() throws {
        var p = try pair()
        try padMix(&p.low, &p.high, now: t0)
        p.low.established = true
        p.high.established = true
        let cells = (p.low.book.counts.freshLinkCells, p.high.book.counts.freshLinkCells)
        XCTAssertEqual(cells.0, 3)
        XCTAssertEqual(cells.1, 4)
        var seen: Set<Data> = [p.low.session.currentKeys.channelKey]
        for i in 1...10 {
            let now = t0.addingTimeInterval(Double(i) * 60)
            if i.isMultiple(of: 3) { try rekey(&p.high, &p.low, now: now) } else { try rekey(&p.low, &p.high, now: now) }
            for session in [p.low.session, p.high.session] {
                XCTAssertEqual(session.epoch, UInt16(i) + 1)
                XCTAssertEqual(session.sendEpoch, UInt16(i) + 1)
                XCTAssertEqual(session.padEpoch, 1, "the epoch of the last mix, inherited")
                XCTAssertTrue(session.isPadSeeded)
            }
            XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
            XCTAssertEqual(try root(p.low.session), try root(p.high.session))
            seen.insert(p.low.session.currentKeys.channelKey)
        }
        XCTAssertEqual(seen.count, 11)
        XCTAssertEqual(p.low.book.counts.freshLinkCells, cells.0, "ordinary rekeys cost no pad")
        XCTAssertEqual(p.high.book.counts.freshLinkCells, cells.1)
    }

    // MARK: On the wire

    /// The two fields ride beside the restart signature, not under it; they come as a pair of
    /// exact lengths or the message does not decode; and a message without them is byte for
    /// byte what protocol 2 writes.
    func testPadFieldsOnTheWire() throws {
        var p = try pair()
        let identity = LocalIdentity.generate()
        var plain = try p.high.session.offer(now: t0)
        var padded = try p.low.padOffer(now: t0)
        let tag = try XCTUnwrap(padded.padTag)

        // Without pad: no record of either tag, nothing decoded.
        XCTAssertFalse(try TLV.decode(plain.encoded).contains { $0.tag == Tag.padRef.rawValue || $0.tag == Tag.padTag.rawValue })
        XCTAssertNil(try PQOffer(decoding: plain.encoded).padRef)
        XCTAssertNil(try PQOffer(decoding: plain.encoded).padTag)
        XCTAssertNil(plain.padFields)

        // With pad: exactly the two records, 3 and 16 bytes, on top of the same message.
        var stripped = padded
        stripped.padRef = nil
        stripped.padTag = nil
        XCTAssertEqual(try records(padded.encoded) { $0.removeAll { $0.tag == 0x58 || $0.tag == 0x59 } }, stripped.encoded)
        XCTAssertEqual(try TLV.decode(padded.encoded).filter { $0.tag == 0x58 }.map(\.value), [Data([0, 0, 0])])
        XCTAssertEqual(try TLV.decode(padded.encoded).filter { $0.tag == 0x59 }.map(\.value), [tag])
        XCTAssertEqual(try PQOffer(decoding: padded.encoded), padded)

        // What a restart signature covers does not know the pad fields.
        XCTAssertEqual(padded.restartInput(channelID: p.channel), stripped.restartInput(channelID: p.channel))
        // One signature for both: they sign the same input, and CryptoKit's Ed25519 is randomized
        // (two signatures over the same bytes differ), so the encodings below are compared with
        // the signature held fixed.
        try padded.signRestart(by: identity, channelID: p.channel)
        stripped.signature = padded.signature
        XCTAssertTrue(try PQOffer(decoding: padded.encoded).hasValidRestartSignature(from: identity.publicIdentity,
                                                                                       channelID: p.channel))
        var moved = padded
        moved.padRef = ref(0, 1)
        XCTAssertTrue(moved.hasValidRestartSignature(from: identity.publicIdentity, channelID: p.channel),
                      "the signature is protocol 2's; the pad fields are bound by their own tag")
        try plain.signRestart(by: identity, channelID: p.channel)
        XCTAssertNil(try PQOffer(decoding: plain.encoded).padRef)

        // Half a pair is never written…
        var half = padded
        half.padTag = nil
        XCTAssertNil(half.padFields)
        XCTAssertEqual(half.encoded, stripped.encoded)
        half = padded
        half.padRef = nil
        XCTAssertEqual(half.encoded, stripped.encoded)
        half = padded
        half.padTag = tag.prefix(15)
        XCTAssertEqual(half.encoded, stripped.encoded)

        // …and never read. The same for an accept.
        let reply = try accept(try p.high.receive(padded, now: t0))
        XCTAssertEqual(try PQAccept(decoding: reply.encoded), reply)
        var bare = reply
        bare.padRef = nil
        bare.padTag = nil
        XCTAssertEqual(try records(reply.encoded) { $0.removeAll { $0.tag == 0x58 || $0.tag == 0x59 } }, bare.encoded)
        let malformed: [(String, (inout [TLVRecord]) -> Void)] = [
            ("reference without tag", { $0.removeAll { $0.tag == 0x59 } }),
            ("tag without reference", { $0.removeAll { $0.tag == 0x58 } }),
            ("tag of 15 bytes", { $0 = $0.map { $0.tag == 0x59 ? TLVRecord(tag: 0x59, value: $0.value.prefix(15)) : $0 } }),
            ("tag of 17 bytes", { $0 = $0.map { $0.tag == 0x59 ? TLVRecord(tag: 0x59, value: $0.value + [0]) : $0 } }),
            ("empty tag", { $0 = $0.map { $0.tag == 0x59 ? TLVRecord(tag: 0x59, value: Data()) : $0 } }),
            ("reference of 2 bytes", { $0 = $0.map { $0.tag == 0x58 ? TLVRecord(tag: 0x58, value: Data([0, 0])) : $0 } }),
            ("reference of 4 bytes", { $0 = $0.map { $0.tag == 0x58 ? TLVRecord(tag: 0x58, value: Data([0, 0, 0, 0])) : $0 } }),
            ("cell 2", { $0 = $0.map { $0.tag == 0x58 ? TLVRecord(tag: 0x58, value: Data([0, 0, 2])) : $0 } }),
            ("a text block", { $0 = $0.map { $0.tag == 0x58 ? TLVRecord(tag: 0x58, value: Data([0, 1, 0])) : $0 } }),
            ("two references", { $0.append(TLVRecord(tag: 0x58, value: Data([0, 0, 1]))) }),
            ("two tags", { $0.append(TLVRecord(tag: 0x59, value: Data(repeating: 7, count: 16))) }),
        ]
        for (what, edit) in malformed {
            XCTAssertThrowsError(try PQOffer(decoding: try records(padded.encoded, edit)), "offer: \(what)")
            XCTAssertThrowsError(try PQAccept(decoding: try records(reply.encoded, edit)), "accept: \(what)")
        }
    }

    /// Sealed, fragmented, sent and put together again by the packet layer, a pad offer and its
    /// accept arrive with their pad fields as they left, and complete the exchange. Half a pair
    /// does not get as far as the session.
    func testAPadExchangeThroughThePacketLayer() throws {
        var p = try pair()
        let now = Date()
        func deliver(_ type: PacketType, _ plaintext: Data, from: Phone, to: Phone) throws -> InboundMessage {
            var channel = try Channel.direct(local: to.identity, peer: from.identity.publicIdentity, name: "peer")
            channel.apply(session: to.session)
            let keys = try XCTUnwrap(from.session.channelKeys(channelID: from.channel, epoch: 0))
            var processor = PacketProcessor(local: to.identity)
            var last: Result<InboundPacket, Error> = .failure(InboundError.incomplete)
            for part in try PacketBuilder(local: from.identity).sealFragmented(type, plaintext: plaintext, keys: keys) {
                last = Result { try processor.process(part, now: now, channelLookup: { _ in channel },
                                                      memberLookup: { _ in from.identity.publicIdentity }) }
            }
            return try last.get().message
        }
        var offer = try p.low.padOffer(now: now)
        try offer.signRestart(by: p.low.identity, channelID: p.channel)
        guard case .pqOffer(let received) = try deliver(.pqOffer, offer.encoded, from: p.low, to: p.high) else {
            return XCTFail("not an offer")
        }
        XCTAssertEqual(received, offer)
        XCTAssertTrue(received.hasValidRestartSignature(from: p.low.identity.publicIdentity, channelID: p.channel))
        guard case .reply(let data) = try p.high.receive(received, now: now),
              case .pqAccept(let reply) = try deliver(.pqAccept, data, from: p.high, to: p.low) else {
            return XCTFail("not answered")
        }
        XCTAssertEqual(reply.padRef, offer.padRef)
        XCTAssertEqual(reply.encoded, data)
        XCTAssertTrue(try p.low.complete(reply, now: now))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertTrue(p.low.session.isPadSeeded)

        var q = try pair()
        let half = try records(try q.low.padOffer(now: now).encoded) { $0.removeAll { $0.tag == Tag.padTag.rawValue } }
        XCTAssertThrowsError(try deliver(.pqOffer, half, from: q.low, to: q.high))
    }

    /// A session saved by a build without Padlink loads and is not pad-seeded; and a session
    /// that never saw pad writes nothing such a build would not have written.
    func testStateWithoutPadStillLoads() throws {
        var p = try pair()
        try rekey(&p.low, &p.high, now: t0)
        _ = try p.low.session.offer(now: t0.addingTimeInterval(60))
        let offer = try p.high.session.offer(now: t0.addingTimeInterval(60))
        _ = try p.low.receive(offer, now: t0.addingTimeInterval(60))
        func keys(_ value: Any) -> [String] {
            if let d = value as? [String: Any] { return d.keys + d.values.flatMap(keys) }
            if let a = value as? [Any] { return a.flatMap(keys) }
            return []
        }
        for session in [p.low.session, p.high.session] {
            let names = keys(try object(session))
            XCTAssertTrue(names.contains("pending") || names.contains("lastAccept"))
            XCTAssertEqual(names.filter { $0.lowercased().contains("pad") }, [],
                           "a protocol-2 session's state names no pad field")
            XCTAssertEqual(try JSONDecoder().decode(PairSession.self, from: try json(session)), session)
        }
        // And the other way: pad state survives its own file.
        var q = try pair()
        try padMix(&q.low, &q.high, now: t0)
        try rekey(&q.low, &q.high, now: t0.addingTimeInterval(60))
        let pending = try q.low.padOffer(now: t0.addingTimeInterval(120))
        _ = try q.high.receive(pending, now: t0.addingTimeInterval(120))
        for session in [q.low.session, q.high.session] {
            let again = try JSONDecoder().decode(PairSession.self, from: try json(session))
            XCTAssertEqual(again, session)
            XCTAssertEqual(again.padEpoch, session.padEpoch)
            XCTAssertEqual(again.pendingPadRef, session.pendingPadRef)
            XCTAssertEqual(again.answeredPadRef, session.answeredPadRef)
        }
        XCTAssertEqual(q.low.session.pendingPadRef, ref(0, 1))
        XCTAssertEqual(q.high.session.answeredPadRef, ref(0, 1))
        // Stripped of everything Padlink added, it is a protocol-2 session again.
        var object = try self.object(q.high.session)
        for key in ["padEpoch", "unconfirmedPadEpoch"] { XCTAssertNotNil(object.removeValue(forKey: key), key) }
        var last = try XCTUnwrap(object["lastAccept"] as? [String: Any])
        XCTAssertNotNil(last.removeValue(forKey: "padRef"))
        object["lastAccept"] = last
        let old = try JSONDecoder().decode(PairSession.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.padEpoch)
        XCTAssertFalse(old.isPadSeeded)
        XCTAssertNil(old.answeredPadRef)
        XCTAssertEqual(old.epoch, q.high.session.epoch)
        XCTAssertEqual(old.currentKeys, q.high.session.currentKeys)
    }

    // MARK: No pad byte in a session

    /// A session goes into the state file, to the Apple Watch and to the notification
    /// extension. With a pending pad offer, and with a stored pad accept, it holds the cell's
    /// reference and the tags, and not one run of eight bytes of the mask or of either key.
    func testNoCellBytesInASavedSession() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let own = try XCTUnwrap(p.low.book.reservedLinkCell(for: offer.offerID))
        let seen = try XCTUnwrap(p.high.book.peerLinkCell(ref(0, 0)))
        XCTAssertEqual(own.mask, seen.mask)
        let secrets = [own.mask, own.offerKey, own.acceptKey]

        // The initiator, offer pending.
        XCTAssertTrue(p.low.session.hasPendingPadOffer)
        let pending = try XCTUnwrap(try object(p.low.session)["pending"] as? [String: Any])
        XCTAssertEqual(try base64(pending, "padTag"), offer.padTag)
        XCTAssertEqual((pending["padRef"] as? [String: Any])?["block"] as? Int, 0)
        XCTAssertEqual(Set(pending.keys), ["offerID", "baseEpoch", "kemSeed", "kemPublicKey", "dhSeed", "created", "padRef", "padTag"])
        for secret in secrets { XCTAssertFalse(try leaks(secret, in: p.low.session)) }
        // (The search does find what is there: the tag, and the offer's public key.)
        XCTAssertTrue(try leaks(try XCTUnwrap(offer.padTag), in: p.low.session))
        XCTAssertTrue(try leaks(offer.kemPublicKey.prefix(32), in: p.low.session))

        // The responder, accept stored.
        let reply = try accept(try p.high.receive(offer, now: t0))
        XCTAssertEqual(p.high.session.answeredPadRef, ref(0, 0))
        let last = try XCTUnwrap(try object(p.high.session)["lastAccept"] as? [String: Any])
        XCTAssertEqual(Set(last.keys), ["offerID", "plaintext", "answeredAt", "offerTimestamp", "padRef"])
        for secret in secrets { XCTAssertFalse(try leaks(secret, in: p.high.session)) }
        XCTAssertTrue(try leaks(try XCTUnwrap(reply.padTag), in: p.high.session))

        // And the initiator once it completed.
        XCTAssertTrue(try p.low.complete(reply, now: t0))
        for secret in secrets { XCTAssertFalse(try leaks(secret, in: p.low.session)) }
        // Nor in print.
        for session in [p.low.session, p.high.session] {
            var dumped = ""
            dump(session, to: &dumped)
            for secret in secrets {
                XCTAssertFalse(dumped.contains(secret.hex))
                XCTAssertFalse(dumped.contains(secret.base64EncodedString()))
            }
        }
    }

    // MARK: Making a pad offer

    /// The tag is made once. Every re-send carries the same reference and tag with the time of
    /// the re-send, needs no cell, and there is one offer at a time.
    func testAPadOfferIsMadeOnceAndReSentUnchanged() throws {
        var p = try pair()
        let first = try p.low.padOffer(now: t0)
        let saved = try json(p.low.session)
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: first.offerID))

        let later = t0.addingTimeInterval(8)
        let again = try p.low.session.offer(now: later)
        XCTAssertEqual(again.timestamp, currentTimestamp(later))
        var expected = first
        expected.timestamp = currentTimestamp(later)
        XCTAssertEqual(again, expected, "only the timestamp differs")
        XCTAssertEqual(again.encoded, expected.encoded)
        XCTAssertNotEqual(again.encoded, first.encoded)
        XCTAssertEqual(try json(p.low.session), saved, "a re-send changes nothing")

        // Asking for a pad offer again, with the same or any other ID and cell, gives that offer.
        let same = try p.low.session.padOffer(offerID: first.offerID, cell: cell, channelID: p.channel, localID: p.low.me,
                                              peerID: p.high.me, now: later)
        XCTAssertEqual(same, expected)
        let foreign = try XCTUnwrap(PadLinkCell(ref: ref(2, 1), bytes: [UInt8](Data.random(count: 96))))
        let other = try p.low.session.padOffer(offerID: .random(), cell: foreign, channelID: p.channel, localID: p.low.me,
                                               peerID: p.high.me, now: later)
        XCTAssertEqual(other, expected, "the pending pad offer, not a second one")
        XCTAssertEqual(try json(p.low.session), saved)

        // The re-sent copy is as good as the first to the responder.
        let reply = try accept(try p.high.receive(again, now: later))
        XCTAssertTrue(try p.low.complete(reply, now: later))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
    }

    /// A pad offer does not replace an offer without pad behind the caller's back: that one has
    /// to be dropped first (§7.3 rule 3). And nothing is made with a cell that is not a link cell.
    func testAPadOfferNeedsThePendingPlainOfferDropped() throws {
        var p = try pair()
        let plain = try p.low.session.offer(now: t0)
        XCTAssertNil(plain.padRef)
        XCTAssertFalse(p.low.session.hasPendingPadOffer)
        XCTAssertNil(p.low.session.pendingPadRef)
        XCTAssertEqual(p.low.session.pendingOfferID, plain.offerID)
        let id = MessageID.random()
        let cell = try XCTUnwrap(p.low.book.reserveLinkCell(for: id))
        let before = try json(p.low.session)
        XCTAssertThrowsError(try p.low.session.padOffer(offerID: id, cell: cell, channelID: p.channel, localID: p.low.me,
                                                        peerID: p.high.me, now: t0)) {
            XCTAssertEqual($0 as? SessionError, .offerPending)
        }
        XCTAssertEqual(try json(p.low.session), before)
        XCTAssertEqual(try p.low.session.offer(now: t0).offerID, plain.offerID, "still the plain offer")

        XCTAssertEqual(p.low.session.dropPendingOffer(), plain.offerID)
        XCTAssertFalse(p.low.session.hasPendingOffer)
        XCTAssertNil(p.low.session.dropPendingOffer(), "nothing left to drop")
        let offer = try p.low.session.padOffer(offerID: id, cell: cell, channelID: p.channel, localID: p.low.me,
                                               peerID: p.high.me, now: t0)
        XCTAssertEqual(offer.offerID, id)
        XCTAssertEqual(offer.padRef, cell.ref)
        XCTAssertNotEqual(offer.kemPublicKey, plain.kemPublicKey, "new one-time keys")
        // The dropped offer's answer completes nothing any more.
        var responder = p.high.session
        let stale = try accept(try responder.receive(offer: plain, channelID: p.channel, localID: p.high.me,
                                                     peerID: p.low.me, now: t0))
        try assertRefused(&p.low, stale, cell: cell, now: t0, "an accept for the dropped offer")
        // The pad offer completes.
        let reply = try accept(try p.high.receive(offer, now: t0))
        XCTAssertTrue(try p.low.complete(reply, now: t0))
        XCTAssertTrue(p.low.session.isPadSeeded)

        // Dropping a pad offer: the session forgets it; its cell is spent by the app and never
        // handed out again.
        var q = try pair()
        let dropped = try q.low.padOffer(now: t0)
        XCTAssertEqual(q.low.session.dropPendingOffer(), dropped.offerID)
        XCTAssertNil(q.low.session.pendingPadRef)
        q.low.tidy()
        XCTAssertNil(q.low.book.reservation)
        XCTAssertEqual(try q.low.padOffer(now: t0).padRef, ref(0, 1))

        // Cells that are not usable link cells: a text block's, and zeroed ones.
        var r = try pair()
        let good = [UInt8](Data.random(count: 96))
        var unusable = [try XCTUnwrap(PadLinkCell(ref: ref(1, 0), bytes: good))]
        for part in 0..<3 {
            var bytes = good
            for i in part * 32 ..< part * 32 + 32 { bytes[i] = 0 }
            unusable.append(try XCTUnwrap(PadLinkCell(ref: ref(0, 0), bytes: bytes)))
        }
        for cell in unusable {
            let before = try json(r.low.session)
            XCTAssertThrowsError(try r.low.session.padOffer(offerID: .random(), cell: cell, channelID: r.channel,
                                                            localID: r.low.me, peerID: r.high.me, now: t0)) {
                XCTAssertEqual($0 as? SessionError, .padCellUnusable)
            }
            XCTAssertEqual(try json(r.low.session), before)
        }
        // At the last epoch there is no pad offer either.
        var last = PairSession.testing(root: .random(count: 32), epoch: .max, channelID: r.channel, now: t0)
        XCTAssertThrowsError(try last.padOffer(offerID: .random(), cell: try XCTUnwrap(r.low.book.reserveLinkCell(for: id)),
                                               channelID: r.channel, localID: r.low.me, peerID: r.high.me, now: t0)) {
            XCTAssertEqual($0 as? SessionError, .epochExhausted)
        }
    }

    // MARK: Offers that are refused

    /// Every way a pad offer can fail its check: ignored, the session byte for byte unchanged,
    /// no pad spent. The genuine offer is still answered afterwards.
    func testPadOffersThatDoNotVerifyAreIgnored() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let lowID = p.low.me, highID = p.high.me, channel = p.channel
        let named = try XCTUnwrap(offer.padRef)
        let cell = try XCTUnwrap(p.high.book.peerLinkCell(named))
        let neighbour = try XCTUnwrap(p.high.book.peerLinkCell(ref(0, 1)))
        func verifies(_ o: PQOffer, _ c: PadLinkCell?) -> Bool {
            PairSession.padOfferVerifies(o, cell: c, channelID: channel, localID: highID, peerID: lowID)
        }
        XCTAssertTrue(verifies(offer, cell))

        var cases: [(String, PQOffer, PadLinkCell?)] = []
        // No cell to check against: the book does not hold it, or it is spent.
        cases.append(("no cell", offer, nil))
        // A tag that is not the tag.
        var bad = offer
        bad.padTag = Data(repeating: 0, count: 16)
        cases.append(("zero tag", bad, cell))
        for bit in [0, 63, 127] {
            bad = offer
            bad.padTag![bit / 8] ^= 1 << UInt8(bit % 8)
            cases.append(("tag bit \(bit) flipped", bad, cell))
        }
        // A genuine tag under the right key, for something else.
        bad = offer
        bad.padTag = offerTag(offer, key: cell.offerKey, channel: channel, initiator: lowID, responder: highID,
                              offerID: .random(), ref: named)
        cases.append(("tag for another offer ID", bad, cell))
        bad = offer
        bad.offerID = .random()
        cases.append(("another offer ID under this tag", bad, cell))
        bad = offer
        bad.padTag = offerTag(offer, key: cell.offerKey, channel: channel, initiator: lowID, responder: highID,
                              baseEpoch: 1, ref: named)
        cases.append(("tag for another base epoch", bad, cell))
        bad = offer
        bad.padTag = offerTag(offer, key: cell.offerKey, channel: .random(), initiator: lowID, responder: highID, ref: named)
        cases.append(("tag for another channel", bad, cell))
        bad = offer
        bad.padTag = offerTag(offer, key: cell.offerKey, channel: channel, initiator: highID, responder: lowID, ref: named)
        cases.append(("initiator and responder swapped", bad, cell))
        bad = offer
        bad.padTag = offerTag(offer, key: cell.acceptKey, channel: channel, initiator: lowID, responder: highID, ref: named)
        cases.append(("tag under the accept key", bad, cell))
        bad = offer
        bad.padTag = offerTag(offer, key: cell.mask, channel: channel, initiator: lowID, responder: highID, ref: named)
        cases.append(("tag under the mask", bad, cell))
        // The public keys are under the tag.
        bad = offer
        bad.kemPublicKey = try PQKEM.generate().publicKey
        cases.append(("another ML-KEM key", bad, cell))
        bad = offer
        bad.dhPublicKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        cases.append(("another X25519 key", bad, cell))
        // The reference and the cell must be the same cell.
        cases.append(("the neighbouring cell passed", offer, neighbour))
        bad = offer
        bad.padRef = ref(0, 1)
        cases.append(("reference moved to the neighbouring cell", bad, cell))
        cases.append(("reference moved, that cell passed", bad, neighbour))
        // Tagged with the true key over a message that names another cell: the tag is right for
        // what it covers, but the cell handed in is not the one the offer names.
        bad.padTag = offerTag(offer, key: cell.offerKey, channel: channel, initiator: lowID, responder: highID, ref: ref(0, 1))
        cases.append(("names one cell, tagged with another's key", bad, cell))
        // Our own half's cell under the same reference is another cell.
        var scratch = p.high.book
        let own = try XCTUnwrap(scratch.reserveLinkCell(for: .random()))
        XCTAssertEqual(own.ref, named)
        XCTAssertNotEqual(own.offerKey, cell.offerKey)
        cases.append(("our own cell of the same name", offer, own))
        // Half a pair, on a message built in memory.
        bad = offer
        bad.padTag = nil
        cases.append(("reference without tag", bad, cell))
        bad = offer
        bad.padRef = nil
        cases.append(("tag without reference", bad, cell))
        bad = offer
        bad.padTag = offer.padTag!.prefix(15)
        cases.append(("short tag", bad, cell))
        // A cell that is no link cell, or whose keys are zero (a spent cell whose mark was lost).
        let bytes = [UInt8](cell.mask + cell.offerKey + cell.acceptKey)
        bad = offer
        bad.padRef = ref(1, 0)
        bad.padTag = offerTag(offer, key: cell.offerKey, channel: channel, initiator: lowID, responder: highID, ref: ref(1, 0))
        cases.append(("a text block's cell", bad, try XCTUnwrap(PadLinkCell(ref: ref(1, 0), bytes: bytes))))
        bad = offer
        bad.padTag = Data(count: 16)
        cases.append(("zeroed cell, zero tag", bad, try XCTUnwrap(PadLinkCell(ref: named, bytes: [UInt8](repeating: 0, count: 96)))))
        var noMask = bytes
        for i in 0..<32 { noMask[i] = 0 }
        cases.append(("cell without a mask", offer, try XCTUnwrap(PadLinkCell(ref: named, bytes: noMask))))

        for (what, forged, given) in cases {
            XCTAssertFalse(verifies(forged, given), what)
            for established in [false, true] {
                try assertIgnored(&p.high, forged, cell: given, established: established, now: t0, what)
            }
        }
        XCTAssertEqual(p.high.session.epoch, 0)
        XCTAssertNil(p.high.session.padEpoch)
        XCTAssertNotNil(p.high.book.peerLinkCell(named), "none of it burned the cell")

        // On the wire, half a pair is not an offer at all.
        XCTAssertThrowsError(try PQOffer(decoding: try records(offer.encoded) { $0.removeAll { $0.tag == Tag.padTag.rawValue } }))

        // The genuine offer, after all that, is answered and completes.
        let reply = try accept(try p.high.receive(offer, now: t0))
        XCTAssertTrue(try p.low.complete(reply, now: t0))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)

        // An offer without pad fields does not verify either, whatever cell comes with it; and a
        // cell passed along with it is simply not used.
        var q = try pair()
        let plain = try q.low.session.offer(now: t0)
        XCTAssertFalse(PairSession.padOfferVerifies(plain, cell: try XCTUnwrap(q.high.book.peerLinkCell(ref(0, 0))),
                                                    channelID: q.channel, localID: q.high.me, peerID: q.low.me))
        let initiatorBefore = q.low.session
        guard case .reply(let data) = try q.high.session.receive(
            offer: plain, channelID: q.channel, localID: q.high.me, peerID: q.low.me,
            padCell: q.high.book.peerLinkCell(ref(0, 0)), now: t0) else { return XCTFail("ignored") }
        XCTAssertNil(try PQAccept(decoding: data).padRef)
        XCTAssertNil(q.high.session.padEpoch)
        XCTAssertNil(q.high.session.answeredPadRef)
        XCTAssertTrue(try q.low.complete(try PQAccept(decoding: data), now: t0))
        let want = try roots(initiatorBefore: initiatorBefore, accept: try PQAccept(decoding: data),
                             ids: (q.low.me, q.high.me), ref: ref(0, 0), mask: Data(count: 32))
        XCTAssertEqual(try root(q.high.session), want.plain, "exactly protocol 2")
    }

    // MARK: Accepts that are refused

    /// The initiator of a pad offer takes only an accept that carries the offer's reference and
    /// a tag under the cell's accept key. Anything else: false, nothing changed, the offer
    /// still pending. In particular a changed ciphertext, which protocol 2 cannot tell from a
    /// real one, is refused here.
    func testPadAcceptsThatDoNotVerifyAreRefused() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let lowID = p.low.me, highID = p.high.me, channel = p.channel
        let named = try XCTUnwrap(offer.padRef)
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: offer.offerID))
        let genuine = try accept(try p.high.receive(offer, now: t0))
        let bytes = [UInt8](cell.mask + cell.offerKey + cell.acceptKey)

        var cases: [(String, PQAccept, PadLinkCell?)] = []
        var bad = genuine
        bad.padRef = nil
        bad.padTag = nil
        cases.append(("no pad fields", bad, cell))
        bad = genuine
        bad.padTag = nil
        cases.append(("reference without tag", bad, cell))
        bad = genuine
        bad.padRef = nil
        cases.append(("tag without reference", bad, cell))
        for bit in [0, 64, 127] {
            bad = genuine
            bad.padTag![bit / 8] ^= 1 << UInt8(bit % 8)
            cases.append(("tag bit \(bit) flipped", bad, cell))
        }
        bad = genuine
        bad.padTag = Data(count: 16)
        cases.append(("zero tag", bad, cell))
        bad = genuine
        bad.padTag = acceptTag(genuine, key: cell.offerKey, channel: channel, initiator: lowID, responder: highID, ref: named)
        cases.append(("tag under the offer key", bad, cell))
        bad = genuine
        bad.padTag = acceptTag(genuine, key: .random(count: 32), channel: channel, initiator: lowID, responder: highID, ref: named)
        cases.append(("tag under some other key", bad, cell))
        bad = genuine
        bad.padTag = acceptTag(genuine, key: cell.acceptKey, channel: channel, initiator: highID, responder: lowID, ref: named)
        cases.append(("initiator and responder swapped", bad, cell))
        bad = genuine
        bad.padTag = acceptTag(genuine, key: cell.acceptKey, channel: .random(), initiator: lowID, responder: highID, ref: named)
        cases.append(("tag for another channel", bad, cell))
        bad = genuine
        bad.padTag = offer.padTag
        cases.append(("the offer's own tag sent back", bad, cell))
        // The reference must be the offer's, even under a tag that is right for the exchange.
        bad = genuine
        bad.padRef = ref(0, 1)
        cases.append(("another reference", bad, cell))
        bad.padTag = acceptTag(genuine, key: cell.acceptKey, channel: channel, initiator: lowID, responder: highID, ref: ref(0, 1))
        cases.append(("another reference, tagged as such", bad, cell))
        // What the tag covers cannot be changed.
        bad = genuine
        bad.kemCiphertext[bad.kemCiphertext.startIndex + 300] ^= 0x04
        cases.append(("ciphertext changed", bad, cell))
        bad = genuine
        bad.dhPublicKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        cases.append(("X25519 key changed", bad, cell))
        // The cell: missing, another one, the same bytes under another name, not a usable cell.
        cases.append(("no cell", genuine, nil))
        cases.append(("the peer's cell of the same name", genuine, try XCTUnwrap(p.low.book.peerLinkCell(named))))
        cases.append(("the cell's bytes under another reference", genuine, try XCTUnwrap(PadLinkCell(ref: ref(0, 1), bytes: bytes))))
        var noMask = bytes
        for i in 0..<32 { noMask[i] = 0 }
        cases.append(("cell without a mask", genuine, try XCTUnwrap(PadLinkCell(ref: named, bytes: noMask))))
        bad = genuine
        bad.padTag = Data(count: 16)
        cases.append(("zeroed cell, zero tag", bad, try XCTUnwrap(PadLinkCell(ref: named, bytes: [UInt8](repeating: 0, count: 96)))))

        let book = p.low.book
        for (what, forged, given) in cases { try assertRefused(&p.low, forged, cell: given, now: t0, what) }
        XCTAssertEqual(p.low.session.epoch, 0)
        XCTAssertNil(p.low.session.padEpoch)
        XCTAssertEqual(p.low.session.pendingPadRef, named)
        XCTAssertEqual(p.low.book, book)
        XCTAssertNotNil(p.low.book.reservedLinkCell(for: offer.offerID), "the cell is still there for the real accept")

        // The real accept still completes.
        XCTAssertTrue(try p.low.complete(genuine, now: t0))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertTrue(p.low.session.isPadSeeded)
    }

    /// An offer made without pad is completed only by an accept without pad fields.
    func testAPadAcceptForAPlainOfferIsRefused() throws {
        var p = try pair()
        let offer = try p.low.session.offer(now: t0)
        let genuine = try accept(try p.high.receive(offer, now: t0))
        XCTAssertNil(genuine.padRef)
        // The best an attacker could bring: pad fields that are right in themselves, made with a
        // real cell of the initiator's half.
        let id = MessageID.random()
        let cell = try XCTUnwrap(p.low.book.reserveLinkCell(for: id))
        var claimed = genuine
        claimed.padRef = cell.ref
        claimed.padTag = acceptTag(genuine, key: cell.acceptKey, channel: p.channel, initiator: p.low.me,
                                   responder: p.high.me, ref: cell.ref)
        XCTAssertNotNil(claimed.padFields)
        for given in [cell, nil] {
            try assertRefused(&p.low, claimed, cell: given, now: t0, "pad fields on the answer to a plain offer")
        }
        var half = genuine
        half.padRef = cell.ref
        try assertRefused(&p.low, half, cell: nil, now: t0, "a lone reference")
        half = genuine
        half.padTag = claimed.padTag
        try assertRefused(&p.low, half, cell: nil, now: t0, "a lone tag")
        XCTAssertNil(p.low.session.padEpoch)

        // A cell handed in with the genuine accept is not used: the result is protocol 2's root.
        let initiatorBefore = p.low.session
        XCTAssertTrue(try p.low.session.receive(accept: genuine, channelID: p.channel, localID: p.low.me, peerID: p.high.me,
                                                padCell: cell, now: t0))
        XCTAssertNil(p.low.session.padEpoch)
        XCTAssertFalse(p.low.session.isPadSeeded)
        let want = try roots(initiatorBefore: initiatorBefore, accept: genuine, ids: (p.low.me, p.high.me), ref: cell.ref,
                             mask: cell.mask)
        XCTAssertEqual(try root(p.low.session), want.plain)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
    }

    /// The pad tag is looked at before anything else touches the accept: neither X25519 nor the
    /// ML-KEM private key sees what an unauthenticated accept carries.
    func testTheAcceptTagIsCheckedBeforeAnyKeyIsUsed() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: offer.offerID))
        let genuine = try accept(try p.high.receive(offer, now: t0))
        let before = p.low.session

        for point in [Data(count: 32), Data([1]) + Data(count: 31)] {
            // A low-order point makes X25519 throw (RatchetTests shows it). Under a tag that no
            // longer fits, nothing throws: the accept was turned down before X25519 ran.
            var bad = genuine
            bad.dhPublicKey = point
            XCTAssertNoThrow(try assertRefused(&p.low, bad, cell: cell, now: t0, "low-order point, tag not for it"))
            // Under a tag made for exactly this accept (only someone holding the cell could), the
            // tag passes and X25519 is what refuses.
            bad.padTag = acceptTag(bad, key: cell.acceptKey, channel: p.channel, initiator: p.low.me, responder: p.high.me,
                                   ref: cell.ref)
            XCTAssertThrowsError(try p.low.session.receive(accept: bad, channelID: p.channel, localID: p.low.me,
                                                           peerID: p.high.me, padCell: cell, now: t0))
            XCTAssertEqual(p.low.session, before, "nothing moved")
        }
        // A ciphertext of the wrong length makes decapsulation throw. Without a valid tag it is
        // never reached, with a good X25519 key or a bad one.
        var short = genuine
        short.kemCiphertext = Data(count: 5)
        XCTAssertNoThrow(try assertRefused(&p.low, short, cell: cell, now: t0, "ciphertext of the wrong length"))
        short.dhPublicKey = Data(count: 32)
        XCTAssertNoThrow(try assertRefused(&p.low, short, cell: cell, now: t0, "both"))
        // One changed bit of a ciphertext of the right length: refused by the tag, where protocol
        // 2 would have decapsulated it.
        var flipped = genuine
        flipped.kemCiphertext[flipped.kemCiphertext.startIndex] ^= 1
        XCTAssertNoThrow(try assertRefused(&p.low, flipped, cell: cell, now: t0, "one bit of the ciphertext"))

        XCTAssertTrue(try p.low.complete(genuine, now: t0))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
    }

    // MARK: Re-sends

    /// The pad offer again: the stored accept, pad fields and all, stamped with the time of the
    /// re-send, byte for byte. No second encapsulation, no second tag, no state change, and no
    /// look at the pad (the cell is long spent). The re-stamped accept completes the initiator.
    func testAReSentPadOfferGetsTheStoredAccept() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let first = try accept(try p.high.receive(offer, now: t0))
        let answered = try json(p.high.session), book = p.high.book
        XCTAssertNil(p.high.book.peerLinkCell(try XCTUnwrap(offer.padRef)), "spent")

        let later = t0.addingTimeInterval(600)
        let again = try p.low.session.offer(now: later)
        XCTAssertEqual(again.offerID, offer.offerID)
        var expected = first
        expected.timestamp = currentTimestamp(later)
        XCTAssertNotEqual(expected.encoded, first.encoded)
        // With no cell (the app's lookup fails: it is spent), established or not.
        for established in [false, true] {
            p.high.established = established
            XCTAssertEqual(try p.high.receive(again, now: later), .reply(expected.encoded))
            XCTAssertEqual(try json(p.high.session), answered, "the responder did not move again")
            XCTAssertEqual(p.high.book, book)
        }
        let second = try accept(try p.high.receive(again, now: later))
        XCTAssertEqual(second.padRef, first.padRef)
        XCTAssertEqual(second.padTag, first.padTag)
        XCTAssertEqual(second.kemCiphertext, first.kemCiphertext)
        XCTAssertEqual(second.dhPublicKey, first.dhPublicKey)
        XCTAssertEqual(second.timestamp, currentTimestamp(later))
        // Even a copy whose pad fields were mangled on the way gets the same answer: the offer
        // ID is all that is looked at.
        var mangled = again
        mangled.padTag = Data(count: 16)
        XCTAssertEqual(try p.high.receive(mangled, now: later), .reply(expected.encoded))

        XCTAssertTrue(try p.low.complete(second, now: later))
        XCTAssertTrue(p.low.session.isPadSeeded)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertEqual(try root(p.low.session), try root(p.high.session))
    }

    // MARK: Established pad (§7.3 rule 1)

    /// Once the pad is established, an offer without pad is answered only from an epoch at which
    /// the session is pad-seeded.
    func testAnEstablishedPhoneAnswersPlainOffersOnlyFromAPadSeededEpoch() throws {
        // From epoch 0: ignored. (Not established, the same offer is answered: protocol 2.)
        var p = try pair()
        let fromZero = try p.low.session.offer(now: t0)
        try assertIgnored(&p.high, fromZero, cell: nil, established: true, now: t0, "plain offer from epoch 0")
        XCTAssertNotNil(try accept(try p.high.receive(fromZero, now: t0)))

        // From a later epoch that never saw pad: ignored.
        var q = try pair()
        try rekey(&q.low, &q.high, now: t0)
        try rekey(&q.high, &q.low, now: t0.addingTimeInterval(60))
        XCTAssertEqual(q.high.session.sendEpoch, 2)
        let fromTwo = try q.low.session.offer(now: t0.addingTimeInterval(120))
        try assertIgnored(&q.high, fromTwo, cell: nil, established: true, now: t0.addingTimeInterval(120),
                          "plain offer from an epoch that is not pad-seeded")
        // A pad offer from that epoch is what an established phone does answer.
        XCTAssertEqual(q.low.session.dropPendingOffer(), fromTwo.offerID)
        q.high.established = true
        q.low.established = true
        try padMix(&q.low, &q.high, now: t0.addingTimeInterval(180))
        XCTAssertEqual(q.high.session.padEpoch, 3)
        XCTAssertTrue(q.high.session.isPadSeeded)

        // From a pad-seeded, confirmed epoch: answered, by either side.
        try rekey(&q.low, &q.high, now: t0.addingTimeInterval(240))
        try rekey(&q.high, &q.low, now: t0.addingTimeInterval(300))
        XCTAssertEqual(q.low.session.epoch, 5)
        XCTAssertEqual(q.low.session.currentKeys, q.high.session.currentKeys)
        XCTAssertEqual(q.low.session.padEpoch, 3)

        // A responder that answered a pad offer and has not been confirmed is not pad-seeded
        // yet: a plain offer from its new epoch waits until the initiator has been heard there.
        var r = try pair()
        r.high.established = true
        let offer = try r.low.padOffer(now: t0)
        XCTAssertTrue(try r.low.complete(try accept(try r.high.receive(offer, now: t0)), now: t0))
        let next = try r.low.session.offer(now: t0.addingTimeInterval(60))
        XCTAssertEqual(next.baseEpoch, 1)
        XCTAssertFalse(r.high.session.isPadSeeded)
        try assertIgnored(&r.high, next, cell: nil, established: true, now: t0.addingTimeInterval(60),
                          "plain offer before the pad-mixed epoch was confirmed")
        r.high.session.peerUsed(epoch: 1)
        XCTAssertTrue(r.high.session.isPadSeeded)
        XCTAssertTrue(try r.low.complete(try accept(try r.high.receive(next, now: t0.addingTimeInterval(60))),
                                         now: t0.addingTimeInterval(60)))
        XCTAssertEqual(r.low.session.currentKeys, r.high.session.currentKeys)
    }

    /// The same rule on the offering side. An offer without pad that was pending when the pad
    /// became established is not completed from an epoch that is not pad-seeded: whoever can
    /// break the key exchange knows that epoch's root and could answer it. (The app drops such
    /// an offer; this is what holds if it has not yet.) A pad offer is completed regardless.
    func testAnEstablishedPhoneCompletesItsPlainOfferOnlyFromAPadSeededEpoch() throws {
        for base in [0, 2] {
            var p = try pair()
            for i in 0..<base { try rekey(&p.low, &p.high, now: t0.addingTimeInterval(Double(i) * 60)) }
            let t1 = t0.addingTimeInterval(hour)
            let offer = try p.low.session.offer(now: t1)
            let reply = try accept(try p.high.receive(offer, now: t1))
            try assertRefused(&p.low, reply, cell: nil, established: true, now: t1, "plain offer from base \(base)")
            try assertRefused(&p.low, reply, cell: p.low.book.reserveLinkCell(for: offer.offerID), established: true,
                              now: t1, "the same, with a cell")
            XCTAssertEqual(p.low.session.epoch, UInt16(base))
            // Not established, it is protocol 2 and completes.
            XCTAssertTrue(try p.low.session.receive(accept: reply, channelID: p.channel, localID: p.low.me,
                                                    peerID: p.high.me, now: t1))
            XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        }
        // Pad offers, and plain ones from a pad-seeded epoch, complete on an established phone.
        var q = try pair()
        q.low.established = true
        q.high.established = true
        try padMix(&q.low, &q.high, now: t0)
        try rekey(&q.low, &q.high, now: t0.addingTimeInterval(60))
        try rekey(&q.high, &q.low, now: t0.addingTimeInterval(120))
        XCTAssertEqual(q.low.session.epoch, 3)
        XCTAssertEqual(q.low.session.currentKeys, q.high.session.currentKeys)
    }

    /// The step-back strip (design review, it-soundness F3 a). The responder answered a pad
    /// offer and has not been confirmed. Someone who can break the key exchange knows the root
    /// it would step back to, and sends a later-stamped offer without pad from that base. The
    /// responder stays on its pad-mixed epoch, established or not, and the genuine exchange
    /// completes.
    func testAPadMixedEpochIsNeverUndoneForAPlainOffer() throws {
        for base in [0, 2] {
            var p = try pair()
            for i in 0..<base { try rekey(&p.low, &p.high, now: t0.addingTimeInterval(Double(i) * 60)) }
            var forger = p.low.session                                   // everything the attacker knows of the base
            let t1 = t0.addingTimeInterval(hour)
            let offer = try p.low.padOffer(now: t1)
            let reply = try accept(try p.high.receive(offer, now: t1))
            XCTAssertEqual(p.high.session.epoch, UInt16(base) + 1)
            XCTAssertEqual(p.high.session.sendEpoch, UInt16(base))
            XCTAssertEqual(p.high.session.padEpoch, UInt16(base) + 1)

            // Later by both clocks: protocol 2 alone would step back for it.
            let t2 = t1.addingTimeInterval(hour)
            let forged = try forger.offer(now: t2)
            XCTAssertEqual(forged.baseEpoch, UInt16(base))
            XCTAssertNil(forged.padRef)
            XCTAssertGreaterThan(forged.timestamp, offer.timestamp)
            for established in [true, false] {
                try assertIgnored(&p.high, forged, cell: nil, established: established, now: t2,
                                  "plain offer against an unconfirmed pad-mixed epoch, base \(base)")
                // Nor with a cell pushed in beside it.
                try assertIgnored(&p.high, forged, cell: p.high.book.peerLinkCell(ref(0, 1)), established: established,
                                  now: t2, "the same, with a cell")
            }
            XCTAssertEqual(p.high.session.padEpoch, UInt16(base) + 1)

            XCTAssertTrue(try p.low.complete(reply, now: t2))
            p.high.session.peerUsed(epoch: p.low.session.sendEpoch)
            XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
            XCTAssertTrue(p.low.session.isPadSeeded)
            XCTAssertTrue(p.high.session.isPadSeeded)
        }
    }

    /// The lost-accept step-back still works where it should. From one pad offer to a NEWER pad
    /// offer: the responder undoes its answer, mixes the new cell, and both converge; the first
    /// cell stays spent. And the pad epoch goes back with the root.
    func testStepBackFromOnePadOfferToANewerOne() throws {
        var p = try pair()
        try padMix(&p.low, &p.high, now: t0)                              // pad-seeded at epoch 1
        try rekey(&p.low, &p.high, now: t0.addingTimeInterval(60))
        try rekey(&p.high, &p.low, now: t0.addingTimeInterval(120))       // epoch 3, pad epoch still 1
        XCTAssertEqual(p.high.session.padEpoch, 1)
        p.low.established = true
        p.high.established = true

        let t1 = t0.addingTimeInterval(hour)
        let first = try p.low.padOffer(now: t1)
        XCTAssertEqual(first.padRef, ref(0, 1))
        XCTAssertEqual(first.baseEpoch, 3)
        _ = try accept(try p.high.receive(first, now: t1))               // the accept is lost
        XCTAssertEqual(p.high.session.epoch, 4)
        XCTAssertEqual(p.high.session.padEpoch, 4)
        XCTAssertFalse(p.high.session.isPadSeeded, "by the letter: it seals under 3 until 4 is confirmed")
        XCTAssertEqual(try object(p.high.session)["unconfirmedPadEpoch"] as? Int, 1, "kept beside the root to step back to")
        let afterFirst = p.high.session

        // The initiator gives up on the first offer (24 hours for a pad offer from a later base)
        // and makes another, with the next cell.
        let t2 = t1.addingTimeInterval(PairSession.offerLifetime + 60)
        p.low.session.expire(now: t2)
        XCTAssertFalse(p.low.session.hasPendingOffer)
        p.low.tidy()
        let second = try p.low.padOffer(now: t2)
        XCTAssertNotEqual(second.offerID, first.offerID)
        XCTAssertEqual(second.padRef, ref(2, 0))
        XCTAssertEqual(second.baseEpoch, 3)
        let initiatorBefore = p.low.session
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: second.offerID))

        let reply = try accept(try p.high.receive(second, now: t2))
        XCTAssertEqual(reply.padRef, ref(2, 0))
        XCTAssertEqual(p.high.session.epoch, 4)
        XCTAssertEqual(p.high.session.padEpoch, 4)
        XCTAssertEqual(p.high.session.answeredPadRef, ref(2, 0))
        XCTAssertEqual(try object(p.high.session)["unconfirmedPadEpoch"] as? Int, 1,
                       "stepping back restored the pad epoch of the root it returned to")
        XCTAssertNotEqual(p.high.session.currentKeys.channelKey, afterFirst.currentKeys.channelKey)
        XCTAssertTrue(try p.low.complete(reply, now: t2))
        p.high.session.peerUsed(epoch: 4)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertEqual(try root(p.low.session), try roots(initiatorBefore: initiatorBefore, accept: reply,
                                                         ids: (p.low.me, p.high.me), ref: ref(2, 0), mask: cell.mask).padded)
        for session in [p.low.session, p.high.session] {
            XCTAssertEqual(session.padEpoch, 4)
            XCTAssertTrue(session.isPadSeeded)
        }
        XCTAssertNil(try object(p.high.session)["unconfirmedPadEpoch"], "gone with the confirmation")
        // Both cells are spent on the responder; the undone answer's stays spent.
        XCTAssertNil(p.high.book.peerLinkCell(ref(0, 1)))
        XCTAssertNil(p.high.book.peerLinkCell(ref(2, 0)))
        // A late copy of the first offer: its cell is gone, so there is nothing to answer it with.
        var late = first
        late.timestamp = currentTimestamp(t2.addingTimeInterval(60))
        XCTAssertEqual(try p.high.receive(late, now: t2.addingTimeInterval(60)), .ignore)

        // A late copy that arrives while the second answer is still unconfirmed is older by the
        // initiator's own clock, and is ignored on that ground too (protocol 2's rule, unchanged).
        var q = try pair()
        let a = try q.low.padOffer(now: t1)
        let lowBeforeAnswer = q.low
        _ = try q.high.receive(a, now: t1)
        q.low.session.dropPendingOffer()
        q.low.tidy()
        let b = try q.low.padOffer(now: t2)
        _ = try q.high.receive(b, now: t2)
        let held = try json(q.high.session)
        let stale = try XCTUnwrap(lowBeforeAnswer.book.reservedLinkCell(for: a.offerID))
        XCTAssertEqual(try q.high.session.receive(offer: a, channelID: q.channel, localID: q.high.me, peerID: q.low.me,
                                                  padCell: stale, now: t2.addingTimeInterval(5)), .ignore)
        XCTAssertEqual(try json(q.high.session), held)
    }

    /// Stepping back over an ORDINARY rekey of a pad-seeded link is still protocol 2's: the
    /// established rule asks about the epoch stepped back to, which is pad-seeded, and the pad
    /// epoch comes back with it. From a base that is not pad-seeded an established phone does
    /// not step back for a plain offer.
    func testStepBackOverAnOrdinaryRekeyKeepsThePadEpoch() throws {
        var p = try pair()
        try padMix(&p.low, &p.high, now: t0)
        try rekey(&p.low, &p.high, now: t0.addingTimeInterval(60))        // epoch 2, pad epoch 1
        p.low.established = true
        p.high.established = true
        let t1 = t0.addingTimeInterval(hour)
        let first = try p.low.session.offer(now: t1)
        _ = try accept(try p.high.receive(first, now: t1))                // lost
        XCTAssertEqual(p.high.session.epoch, 3)
        XCTAssertEqual(p.high.session.sendEpoch, 2)
        XCTAssertEqual(p.high.session.padEpoch, 1)
        XCTAssertTrue(p.high.session.isPadSeeded)

        let t2 = t1.addingTimeInterval(PairSession.offerLifetime + 60)
        p.low.session.expire(now: t2)
        let second = try p.low.session.offer(now: t2)
        XCTAssertNotEqual(second.offerID, first.offerID)
        let reply = try accept(try p.high.receive(second, now: t2))
        XCTAssertTrue(try p.low.complete(reply, now: t2))
        p.high.session.peerUsed(epoch: 3)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        for session in [p.low.session, p.high.session] {
            XCTAssertEqual(session.epoch, 3)
            XCTAssertEqual(session.padEpoch, 1)
            XCTAssertTrue(session.isPadSeeded)
        }

        // Not pad-seeded at the base: an established responder that answered a plain offer
        // before the pad was established does not step back for another plain one.
        var q = try pair()
        try rekey(&q.low, &q.high, now: t0)
        let x1 = try q.low.session.offer(now: t1)
        _ = try accept(try q.high.receive(x1, now: t1))                   // answered while not established; lost
        q.low.session.expire(now: t2)
        let x2 = try q.low.session.offer(now: t2)
        try assertIgnored(&q.high, x2, cell: nil, established: true, now: t2, "plain step-back from a base without pad")
        // A pad offer from that base does step it back.
        q.high.established = true
        XCTAssertEqual(q.low.session.dropPendingOffer(), x2.offerID)
        let padded = try q.low.padOffer(now: t2.addingTimeInterval(60))
        XCTAssertEqual(padded.baseEpoch, 1)
        let answer = try accept(try q.high.receive(padded, now: t2.addingTimeInterval(60)))
        XCTAssertTrue(try q.low.complete(answer, now: t2.addingTimeInterval(60)))
        q.high.session.peerUsed(epoch: 2)
        XCTAssertEqual(q.low.session.currentKeys, q.high.session.currentKeys)
        XCTAssertEqual(q.high.session.padEpoch, 2)
        XCTAssertTrue(q.high.session.isPadSeeded)
    }

    // MARK: Offers that cross

    /// Both phones offer with pad from the same base. Protocol 2's tie-break is untouched: the
    /// lower identity's offer stands, the other phone answers it. One cell is mixed; the
    /// loser's reserved cell is spent and never issued again.
    func testCrossingPadOffersTheLowerIdentityWins() throws {
        var p = try pair()
        let fromLow = try p.low.padOffer(now: t0), fromHigh = try p.high.padOffer(now: t0)
        XCTAssertEqual(fromLow.padRef, ref(0, 0))
        XCTAssertEqual(fromHigh.padRef, ref(0, 0), "each names cell 0 of block 0 of its OWN half")
        XCTAssertNotEqual(fromLow.padTag, fromHigh.padTag)
        XCTAssertEqual(p.low.book.counts.freshLinkCells, 3)
        XCTAssertEqual(p.high.book.counts.freshLinkCells, 3)

        // The low phone wins: it ignores the other offer although its tag verifies, and the
        // cell that offer names is not consumed.
        XCTAssertTrue(PairSession.padOfferVerifies(fromHigh, cell: p.low.book.peerLinkCell(ref(0, 0)), channelID: p.channel,
                                                   localID: p.low.me, peerID: p.high.me))
        let lowBefore = try json(p.low.session), lowBook = p.low.book
        for established in [false, true] {
            p.low.established = established
            XCTAssertEqual(try p.low.receive(fromHigh, now: t0), .ignore)
        }
        XCTAssertEqual(try json(p.low.session), lowBefore)
        XCTAssertEqual(p.low.book, lowBook)
        XCTAssertNotNil(p.low.book.peerLinkCell(ref(0, 0)))

        // The high phone loses: it answers, and its own offer is gone.
        let reply = try accept(try p.high.receive(fromLow, now: t0))
        XCTAssertFalse(p.high.session.hasPendingOffer)
        XCTAssertNil(p.high.session.pendingPadRef)
        XCTAssertNil(p.high.book.reservation, "the app spent the cell of the offer the session dropped")
        XCTAssertTrue(try p.low.complete(reply, now: t0))
        p.high.session.peerUsed(epoch: 1)
        for session in [p.low.session, p.high.session] {
            XCTAssertEqual(session.epoch, 1)
            XCTAssertEqual(session.padEpoch, 1)
            XCTAssertTrue(session.isPadSeeded)
        }
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertEqual(try root(p.low.session), try root(p.high.session))

        // In the books: the exchange consumed one cell, the low phone's cell 0 of block 0, on
        // both phones. The high phone also zeroed the cell of its abandoned offer. Nothing else.
        func zeroCells(_ book: PadBook, block: UInt16) throws -> [Int] {
            let bytes = try XCTUnwrap(PadTests.stored(book, block: block))
            return (0..<4).filter { slot in bytes[slot * 96 ..< slot * 96 + 96].allSatisfy { $0 == 0 } }
        }
        XCTAssertEqual(try zeroCells(p.low.book, block: 0), [0])
        XCTAssertEqual(try zeroCells(p.high.book, block: 0), [0, 2])
        XCTAssertEqual(try zeroCells(p.low.book, block: 2), [])
        XCTAssertEqual(try zeroCells(p.high.book, block: 2), [])
        XCTAssertEqual(p.low.book.counts.freshLinkCells, 3)
        XCTAssertEqual(p.high.book.counts.freshLinkCells, 3)
        // The loser's cell is never reissued: not to a new offer, and not to the old one.
        XCTAssertNil(p.high.book.reservedLinkCell(for: fromHigh.offerID))
        XCTAssertEqual(p.high.book.reserveLinkCell(for: .random())?.ref, ref(0, 1))
        // The abandoned offer, turning up again, finds both phones past its base.
        XCTAssertEqual(try p.low.receive(fromHigh, now: t0.addingTimeInterval(60)), .ignore)
        XCTAssertEqual(p.low.session.epoch, 1)
    }

    /// Mixed kinds. The low phone has a plain offer pending when the high phone's pad offer
    /// arrives: by the tie-break it is ignored, and its cell stays fresh, because it must be
    /// answerable once the low phone has dropped its own offer (§7.3 rule 3). The other way
    /// round, the high phone simply answers.
    func testAPadOfferCrossingAPlainOne() throws {
        var p = try pair()
        let plain = try p.low.session.offer(now: t0)
        let padded = try p.high.padOffer(now: t0)
        XCTAssertEqual(try p.low.receive(padded, now: t0), .ignore)
        XCTAssertNotNil(p.low.book.peerLinkCell(ref(0, 0)), "verified, not answered, not spent")
        XCTAssertEqual(p.low.session.pendingOfferID, plain.offerID)
        // The high phone, established, does not answer the plain offer from epoch 0.
        p.high.established = true
        XCTAssertEqual(try p.high.receive(plain, now: t0), .ignore)
        XCTAssertEqual(p.high.session.pendingPadRef, ref(0, 0))
        // The low phone became established by verifying that tag, and drops its plain offer.
        p.low.established = true
        XCTAssertEqual(p.low.session.dropPendingOffer(), plain.offerID)
        let again = try p.high.session.offer(now: t0.addingTimeInterval(8))
        XCTAssertEqual(again.padTag, padded.padTag)
        let reply = try accept(try p.low.receive(again, now: t0.addingTimeInterval(8)))
        XCTAssertTrue(try p.high.complete(reply, now: t0.addingTimeInterval(8)))
        p.low.session.peerUsed(epoch: 1)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertTrue(p.low.session.isPadSeeded)
        XCTAssertTrue(p.high.session.isPadSeeded)

        var q = try pair()
        let padFromLow = try q.low.padOffer(now: t0)
        _ = try q.high.session.offer(now: t0)
        let answer = try accept(try q.high.receive(padFromLow, now: t0))
        XCTAssertFalse(q.high.session.hasPendingOffer)
        XCTAssertTrue(try q.low.complete(answer, now: t0))
        XCTAssertEqual(q.low.session.currentKeys, q.high.session.currentKeys)
    }

    // MARK: Expiry (§7.2)

    /// A pad offer from epoch 0 is the restart of a link that carries nothing until it
    /// completes: it does not expire. Every other pending offer keeps the 24-hour life.
    func testAPadOfferFromEpochZeroDoesNotExpire() throws {
        let twoDays = 48 * hour
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        p.low.session.expire(now: t0.addingTimeInterval(twoDays))
        XCTAssertTrue(p.low.session.hasPendingPadOffer)
        XCTAssertEqual(p.low.session.pendingOfferID, offer.offerID)
        // Still the same offer, and still answerable, a month on.
        let muchLater = t0.addingTimeInterval(30 * 24 * hour)
        p.low.session.expire(now: muchLater)
        let again = try p.low.session.offer(now: muchLater)
        XCTAssertEqual(again.offerID, offer.offerID)
        XCTAssertEqual(again.padTag, offer.padTag)
        XCTAssertTrue(try p.low.complete(try accept(try p.high.receive(again, now: muchLater)), now: muchLater))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)

        // An offer without pad from epoch 0: gone after a day, as before.
        var q = try pair()
        _ = try q.low.session.offer(now: t0)
        q.low.session.expire(now: t0.addingTimeInterval(23 * hour))
        XCTAssertTrue(q.low.session.hasPendingOffer)
        q.low.session.expire(now: t0.addingTimeInterval(twoDays))
        XCTAssertFalse(q.low.session.hasPendingOffer)

        // A pad offer from a later epoch: a day, like any other. Its cell is then spent.
        var r = try pair()
        for i in 1...3 { try rekey(&r.low, &r.high, now: t0.addingTimeInterval(Double(i) * 60)) }
        let t1 = t0.addingTimeInterval(hour)
        let late = try r.low.padOffer(now: t1)
        XCTAssertEqual(late.baseEpoch, 3)
        r.low.session.expire(now: t1.addingTimeInterval(23 * hour))
        XCTAssertTrue(r.low.session.hasPendingPadOffer)
        r.low.session.expire(now: t1.addingTimeInterval(twoDays))
        XCTAssertFalse(r.low.session.hasPendingOffer)
        XCTAssertNil(r.low.session.pendingPadRef)
        r.low.tidy()
        XCTAssertNil(r.low.book.reservedLinkCell(for: late.offerID))
        XCTAssertEqual(try r.low.padOffer(now: t1.addingTimeInterval(twoDays)).padRef, ref(0, 1))
    }
}
