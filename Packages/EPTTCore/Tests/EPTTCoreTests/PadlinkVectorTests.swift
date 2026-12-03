import XCTest
@testable import EPTTCore

/// Checks the Padlink code against vectors produced by tools/reference/padlink_ref.py, an
/// independent implementation of docs/PADLINK.md. Every vector is rebuilt here from the same
/// inputs, through the package's own API wherever there is one.
final class PadlinkVectorTests: XCTestCase {
    private var v: [String: Any] = [:]

    override func setUpWithError() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "padlink_vectors", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        v = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func dict(_ key: String, in d: [String: Any]? = nil) throws -> [String: Any] {
        try XCTUnwrap((d ?? v)[key] as? [String: Any], "missing \(key)")
    }

    private func list(_ key: String, in d: [String: Any]? = nil) throws -> [[String: Any]] {
        try XCTUnwrap((d ?? v)[key] as? [[String: Any]], "missing \(key)")
    }

    private func hex(_ key: String, in d: [String: Any]? = nil) throws -> Data {
        try XCTUnwrap(Data(hex: try XCTUnwrap((d ?? v)[key] as? String, "missing \(key)")))
    }

    private func int(_ key: String, in d: [String: Any]) throws -> Int {
        try XCTUnwrap((d[key] as? NSNumber)?.intValue, "missing \(key)")
    }

    private func block(_ index: Int) throws -> Data {
        let entry = try XCTUnwrap(try list("blocks").first { ($0["index"] as? NSNumber)?.intValue == index })
        return try hex("bytes", in: entry)
    }

    private func channelID() throws -> ChannelID { try ChannelID(bytes: try hex("channel_id")) }

    /// A book holding one confirmed block.
    private func book(low: Bool, block index: Int) throws -> PadBook {
        var book = PadBook(localIsLow: low, marker: Data())
        XCTAssertTrue(book.store(block: UInt16(index), bytes: try block(index)))
        XCTAssertTrue(book.markSendUsable(UInt16(index)))
        return book
    }

    func testGeometryAndTags() throws {
        let g = try dict("geometry")
        XCTAssertEqual(PadGeometry.blockLength, try int("block", in: g))
        XCTAssertEqual(PadGeometry.halfLength, try int("half", in: g))
        XCTAssertEqual(PadGeometry.cellLength, try int("cell", in: g))
        XCTAssertEqual(PadGeometry.keyLength, try int("key", in: g))
        XCTAssertEqual(PadGeometry.streamLength, try int("stream", in: g))
        XCTAssertEqual(PadGeometry.maxTextBytes, try int("max_text", in: g))
        XCTAssertEqual(PadGeometry.padTextLength, try int("pad_text", in: g))
        XCTAssertEqual(PadGeometry.chunkLength, try int("chunk", in: g))
        XCTAssertEqual(PadGeometry.chunksPerBlock, try int("chunks", in: g))
        let tags = try dict("tags")
        XCTAssertEqual(Int(Tag.padRef.rawValue), try int("pad_ref", in: tags))
        XCTAssertEqual(Int(Tag.padTag.rawValue), try int("pad_tag", in: tags))
        XCTAssertEqual(Int(Tag.padSealed.rawValue), try int("pad_sealed", in: tags))
        // The direct channel ID is protocol 2's, and the low phone is the lower identity ID.
        let low = try IdentityID(bytes: try hex("low_id")), high = try IdentityID(bytes: try hex("high_id"))
        XCTAssertEqual(ChannelKeys.directChannelID(high, low), try channelID())
        XCTAssertTrue(PadBook.isLow(local: low, peer: high))
        XCTAssertFalse(PadBook.isLow(local: high, peer: low))
    }

    func testPadReferences() throws {
        let refs = try dict("pad_refs")
        for entry in try list("valid", in: refs) {
            let ref = try XCTUnwrap(PadRef(block: UInt16(try int("block", in: entry)), cell: UInt8(try int("cell", in: entry))))
            XCTAssertEqual(ref.encoded, try hex("encoded", in: entry))
            XCTAssertEqual(PadRef(encoded: try hex("encoded", in: entry)), ref)
            XCTAssertEqual(ref.kind.rawValue, entry["kind"] as? String)
        }
        for bad in try XCTUnwrap(refs["invalid"] as? [String]) {
            XCTAssertNil(PadRef(encoded: try XCTUnwrap(Data(hex: bad))), bad)
        }
    }

    /// Cell offsets and the split of a link cell, through the book: the low phone reserves its
    /// own cells in order, and the same cells are what the high phone looks up as the peer's.
    func testLinkCells() throws {
        for entry in try list("blocks") where entry["kind"] as? String == "link" {
            let index = try int("index", in: entry)
            for owner in ["low", "high"] {
                var own = try book(low: owner == "low", block: index)
                let peer = try book(low: owner != "low", block: index)
                for cell in try list("cells", in: entry) where cell["owner"] as? String == owner {
                    let ref = try XCTUnwrap(PadRef(encoded: try hex("ref", in: cell)))
                    let offerID = MessageID.random()
                    let taken = try XCTUnwrap(own.reserveLinkCell(for: offerID))
                    XCTAssertEqual(taken.ref, ref)
                    let seen = try XCTUnwrap(peer.peerLinkCell(ref))
                    for c in [taken, seen] {
                        XCTAssertEqual(c.mask, try hex("mask", in: cell))
                        XCTAssertEqual(c.offerKey, try hex("offer_key", in: cell))
                        XCTAssertEqual(c.acceptKey, try hex("accept_key", in: cell))
                    }
                    let offset = try int("offset", in: cell)
                    XCTAssertEqual(try block(index).subdata(in: offset ..< offset + 32), taken.mask)
                    own.spendReserved(offerID: offerID)
                }
            }
        }
    }

    func testBlockDigests() throws {
        let d = try dict("block_digest")
        let low = try hex("card_low", in: d), high = try hex("card_high", in: d)
        for entry in try list("digests", in: d) {
            let index = try int("index", in: entry)
            XCTAssertEqual(PadBlockDigest.compute(cardLow: low, cardHigh: high, index: UInt16(index), block: try block(index)),
                           try hex("digest", in: entry))
        }
        XCTAssertEqual(PadBlockDigest.compute(cardLow: low, cardHigh: high, index: 2, block: try block(0)),
                       try hex("block_0_as_index_2", in: d))
        XCTAssertEqual(PadBlockDigest.compute(cardLow: high, cardHigh: low, index: 0, block: try block(0)),
                       try hex("block_0_cards_swapped", in: d))
        XCTAssertNil(PadBlockDigest.compute(cardLow: low, cardHigh: high, index: 0, block: try block(0).dropLast()))
    }

    func testTextsSealAndOpen() throws {
        let channel = try channelID()
        for t in try list("texts") {
            let senderIsLow = t["sender"] as? String == "low"
            let index = try int("block", in: t), cell = try int("cell", in: t)
            let sender = try IdentityID(bytes: try hex("sender_id", in: t))
            let messageID = try MessageID(bytes: try hex("message_id", in: t))
            let timestamp = try XCTUnwrap((t["timestamp"] as? NSNumber)?.uint64Value)
            let text = try XCTUnwrap(t["text"] as? String)
            XCTAssertEqual(Data(text.utf8), try hex("text_utf8", in: t))
            let ref = try XCTUnwrap(PadRef(block: UInt16(index), cell: UInt8(cell)))

            // The MAC input and the tag, from the vector's own cell.
            let entry = try XCTUnwrap(try list("blocks").first { ($0["index"] as? NSNumber)?.intValue == index })
            let cellEntry = try XCTUnwrap(try list("cells", in: entry).first {
                $0["owner"] as? String == (senderIsLow ? "low" : "high") && ($0["cell"] as? NSNumber)?.intValue == cell
            })
            let input = try XCTUnwrap(PadMAC.textInput(channelID: channel, senderID: sender, messageID: messageID,
                                                       padRef: ref, timestamp: timestamp, ciphertext: try hex("ct", in: t)))
            XCTAssertEqual(input, try hex("mac_input", in: t))
            XCTAssertEqual(Poly1305.tag(key: try hex("mac_key", in: cellEntry), message: input), try hex("tag", in: t))
            XCTAssertEqual(Data(zip(try hex("plain", in: t), try hex("stream", in: cellEntry)).map { $0 ^ $1 }),
                           try hex("ct", in: t))

            // The book seals the same bytes. Text cells go lowest first, so cell 1 follows cell 0.
            var own = try book(low: senderIsLow, block: index)
            if cell == 1 {
                _ = try own.sealText("burn cell 0", channelID: channel, senderID: sender, messageID: .random(), timestamp: 1)
            }
            let sealed = try own.sealText(text, channelID: channel, senderID: sender, messageID: messageID,
                                          timestamp: timestamp)
            XCTAssertEqual(sealed, try hex("pad_text", in: t))

            // And the peer's book opens the reference's bytes.
            var peer = try book(low: !senderIsLow, block: index)
            XCTAssertEqual(peer.openText(try hex("pad_text", in: t), channelID: channel, senderID: sender,
                                         messageID: messageID, timestamp: timestamp), .opened(text))
        }
    }

    func testAlertPadSealing() throws {
        let d = try dict("alert_pad")
        let key = CallAlert.padTextKey(try hex("text_key", in: d))
        XCTAssertEqual(key, try hex("key", in: d))
        XCTAssertNotEqual(key, CallAlert.textKey(try hex("text_key", in: d)), "a pad text has its own key")
        let sealed = try Primitives.aeadSeal(key: key, nonce: Data(count: 12), plaintext: try hex("pad_text", in: d),
                                             aad: try hex("message_id", in: d))
        XCTAssertEqual(sealed, try hex("pad_sealed", in: d))
        XCTAssertEqual(sealed.count, CallAlert.padSealedLength)
    }

    /// The pad-mixed exchange of §7.1: MAC inputs, tags, transcript and root, all from the
    /// functions the ratchet itself uses (`PadMAC`, `PairSession.padTranscript`, `.padRatchet`,
    /// `.padOfferVerifies`), against the Python reference's numbers.
    func testExchanges() throws {
        let channel = try channelID()
        for e in try list("exchanges") {
            let initiatorIsLow = e["initiator"] as? String == "low"
            let initiator = try IdentityID(bytes: try hex("initiator_id", in: e))
            let responder = try IdentityID(bytes: try hex("responder_id", in: e))
            XCTAssertEqual(PadBook.isLow(local: initiator, peer: responder), initiatorIsLow)
            let offerID = try MessageID(bytes: try hex("offer_id", in: e))
            let baseEpoch = UInt16(try int("base_epoch", in: e))
            let ref = try XCTUnwrap(PadRef(encoded: try hex("pad_ref", in: e)))
            XCTAssertEqual(Int(ref.block), try int("block", in: e))
            XCTAssertEqual(Int(ref.cell), try int("cell", in: e))

            // The initiator takes the cell from its book (burning cell 0 first if the vector
            // uses cell 1: link cells are taken in order); the responder looks the same cell up.
            var own = try book(low: initiatorIsLow, block: Int(ref.block))
            if ref.cell == 1 {
                let burned = MessageID.random()
                XCTAssertNotNil(own.reserveLinkCell(for: burned))
                own.spendReserved(offerID: burned)
            }
            let cell = try XCTUnwrap(own.reserveLinkCell(for: offerID))
            XCTAssertEqual(cell.ref, ref)
            let seen = try XCTUnwrap(try book(low: !initiatorIsLow, block: Int(ref.block)).peerLinkCell(ref))
            for c in [cell, seen] {
                XCTAssertEqual(c.mask, try hex("mask", in: e))
                XCTAssertEqual(c.offerKey, try hex("offer_key", in: e))
                XCTAssertEqual(c.acceptKey, try hex("accept_key", in: e))
            }

            let offerInput = try XCTUnwrap(PadMAC.offerInput(
                channelID: channel, initiatorID: initiator, responderID: responder, offerID: offerID, baseEpoch: baseEpoch,
                kemPublicKey: try hex("kem_public_key", in: e), dhPublicKey: try hex("dh_public_key", in: e), padRef: ref))
            XCTAssertEqual(offerInput.count, try int("m_offer_length", in: e))
            XCTAssertEqual(Primitives.sha256(offerInput), try hex("m_offer_sha256", in: e))
            XCTAssertEqual(Poly1305.tag(key: cell.offerKey, message: offerInput), try hex("offer_tag", in: e))
            XCTAssertTrue(Poly1305.verify(tag: try hex("offer_tag", in: e), key: seen.offerKey, message: offerInput))

            let acceptInput = try XCTUnwrap(PadMAC.acceptInput(
                channelID: channel, initiatorID: initiator, responderID: responder, offerID: offerID, baseEpoch: baseEpoch,
                kemCiphertext: try hex("kem_ciphertext", in: e), dhPublicKey: try hex("dh_public_key_responder", in: e),
                padRef: ref))
            XCTAssertEqual(acceptInput.count, try int("m_accept_length", in: e))
            XCTAssertEqual(Primitives.sha256(acceptInput), try hex("m_accept_sha256", in: e))
            XCTAssertEqual(Poly1305.tag(key: seen.acceptKey, message: acceptInput), try hex("accept_tag", in: e))
            XCTAssertTrue(Poly1305.verify(tag: try hex("accept_tag", in: e), key: cell.acceptKey, message: acceptInput))

            // The messages as the ratchet sees them, and the ratchet's own derivations.
            let offer = PQOffer(offerID: offerID, baseEpoch: baseEpoch, timestamp: 0,
                                kemPublicKey: try hex("kem_public_key", in: e), dhPublicKey: try hex("dh_public_key", in: e),
                                padRef: ref, padTag: try hex("offer_tag", in: e))
            let accept = PQAccept(offerID: offerID, baseEpoch: baseEpoch, timestamp: 0,
                                  kemCiphertext: try hex("kem_ciphertext", in: e),
                                  dhPublicKey: try hex("dh_public_key_responder", in: e),
                                  padRef: ref, padTag: try hex("accept_tag", in: e))
            XCTAssertTrue(PairSession.padOfferVerifies(offer, cell: seen, channelID: channel, localID: responder,
                                                       peerID: initiator))
            XCTAssertFalse(PairSession.padOfferVerifies(offer, cell: seen, channelID: channel, localID: initiator,
                                                        peerID: responder), "the roles are under the tag")
            let transcript = PairSession.padTranscript(offer: offer, accept: accept, a: initiator, b: responder, padRef: ref)
            XCTAssertEqual(transcript, try hex("transcript", in: e))
            XCTAssertEqual(PairSession.padTranscript(offer: offer, accept: accept, a: responder, b: initiator, padRef: ref),
                           transcript, "the same on both phones")
            XCTAssertNotEqual(PairSession.transcript(offer: offer, accept: accept, a: initiator, b: responder), transcript)
            let kemSecret = try hex("kem_ss", in: e), dhSecret = try hex("dh", in: e), root = try hex("root", in: e)
            let unmasked = PairSession.ratchet(root: root, kemSecret: kemSecret, dhSecret: dhSecret, transcript: transcript)
            XCTAssertEqual(unmasked, try hex("root_unmasked", in: e))
            XCTAssertEqual(PairSession.padRatchet(root: root, kemSecret: kemSecret, dhSecret: dhSecret,
                                                  transcript: transcript, mask: cell.mask), try hex("root_next", in: e))
            XCTAssertNotEqual(try hex("root_next", in: e), unmasked)
            // A mask of any other length is no mask.
            for length in [0, 16, 31, 33, 64] {
                XCTAssertNil(PairSession.padRatchet(root: root, kemSecret: kemSecret, dhSecret: dhSecret,
                                                    transcript: transcript, mask: Data(repeating: 1, count: length)))
            }
        }
    }
}
