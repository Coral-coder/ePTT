import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import EPTTCore

/// Padlink under attack: the pad book and the session ratchet together, played the way the app
/// plays them, against someone who records, withholds, replays, reflects and re-stamps
/// everything on the network (PADLINK.md §1). These are the traces of the design review
/// (it-soundness F1 to F3) and the ones a second reading of the implementation asked for. What
/// each test pins down is a "refuses", "never" or "only if" of §3, §6.2 and §7; breaking the
/// rule in the source makes the test fail.
final class PadAttackTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let hour: TimeInterval = 3600

    // MARK: Helpers

    /// One phone: session, pad book, and a record of every pad-tagged message it ever let out,
    /// by the cell whose key tagged it. The methods are the app's part (§6.2, §6.3).
    struct Phone {
        let identity: LocalIdentity
        let peerIdentity: PublicIdentity
        var me: IdentityID { identity.id }
        var peer: IdentityID { peerIdentity.id }
        let channel: ChannelID
        var session: PairSession
        var book: PadBook
        var established = false
        /// Every offer made under a cell's offer key, timestamps and signature aside (they are
        /// outside the tag): one key may only ever have tagged one of these.
        var offersTagged: [PadRef: Set<Data>] = [:]
        /// The same for accepts, by the cell of the PEER's half whose accept key tagged them.
        var acceptsTagged: [PadRef: Set<Data>] = [:]

        static func untimed(_ offer: PQOffer) -> Data {
            var o = offer
            o.timestamp = 0
            o.signature = nil
            return o.encoded
        }

        static func untimed(_ accept: PQAccept) -> Data {
            var a = accept
            a.timestamp = 0
            return a.encoded
        }

        mutating func note(_ offer: PQOffer) {
            if let ref = offer.padRef { offersTagged[ref, default: []].insert(Phone.untimed(offer)) }
        }

        mutating func padOffer(now: Date) throws -> PQOffer {
            let id = MessageID.random()
            let cell = try XCTUnwrap(book.reserveLinkCell(for: id), "no link cell left to take")
            let offer = try session.padOffer(offerID: id, cell: cell, channelID: channel, localID: me, peerID: peer, now: now)
            note(offer)
            return offer
        }

        /// The pending offer again, as every retransmission sends it.
        mutating func resend(now: Date) throws -> PQOffer {
            let offer = try session.offer(now: now)
            note(offer)
            return offer
        }

        mutating func receive(_ offer: PQOffer, now: Date) throws -> PairSession.OfferResult {
            let cell = offer.padRef.flatMap { book.peerLinkCell($0) }
            let result = try session.receive(offer: offer, channelID: channel, localID: me, peerID: peer,
                                             padCell: cell, established: established, now: now)
            if case .reply(let data) = result {
                if let ref = session.answeredPadRef { book.spendPeerLinkCell(ref) }
                tidy()
                let accept = try PQAccept(decoding: data)
                if let ref = accept.padRef { acceptsTagged[ref, default: []].insert(Phone.untimed(accept)) }
            }
            return result
        }

        mutating func complete(_ accept: PQAccept, now: Date) throws -> Bool {
            let cell = session.pendingOfferID.flatMap { book.reservedLinkCell(for: $0) }
            let done = try session.receive(accept: accept, channelID: channel, localID: me, peerID: peer,
                                           padCell: cell, established: established, now: now)
            if done { tidy() }
            return done
        }

        /// §6.3, at launch and after any change of session.
        mutating func tidy() {
            if let ref = session.answeredPadRef { book.spendPeerLinkCell(ref) }
            if let held = book.reservation, held.offerID != session.pendingOfferID {
                book.spendReserved(offerID: held.offerID)
            }
            if let id = session.pendingOfferID, session.hasPendingPadOffer, book.reservedLinkCell(for: id) == nil {
                session.dropPendingOffer()
            }
        }

        /// A new session from epoch 0: a reset, a restart, or state that was lost.
        mutating func startOver(now: Date) throws {
            session = try PairSession.bootstrap(local: identity, peer: peerIdentity, channelID: channel, now: now)
            tidy()
        }

        /// Both files written and read back: a relaunch.
        mutating func relaunch() throws {
            session = try JSONDecoder().decode(PairSession.self, from: try JSONEncoder().encode(session))
            book = try JSONDecoder().decode(PadBook.self, from: try JSONEncoder().encode(book))
            tidy()
        }
    }

    struct Pair {
        var low: Phone
        var high: Phone
        var channel: ChannelID { low.channel }
        /// The blocks' true bytes, which only the two books (and this test) know.
        var truth: [UInt16: Data] = [:]

        /// The true 96 bytes of a cell of the low or the high phone's half.
        func cell(_ ref: PadRef, ownerIsLow: Bool) -> [UInt8] {
            let start = (ownerIsLow ? 0 : PadGeometry.halfLength) + Int(ref.cell) * PadGeometry.cellLength
            return Array([UInt8](truth[ref.block]!)[start ..< start + PadGeometry.cellLength])
        }
    }

    func pair(blocks: [UInt16] = [0, 1, 2, 3]) throws -> Pair {
        let x = LocalIdentity.generate(), y = LocalIdentity.generate()
        let (lo, hi) = x.id < y.id ? (x, y) : (y, x)
        let a = try Channel.direct(local: lo, peer: hi.publicIdentity, name: "high")
        let b = try Channel.direct(local: hi, peer: lo.publicIdentity, name: "low")
        var lowBook = PadBook(localIsLow: true, marker: Data("install".utf8))
        var highBook = PadBook(localIsLow: false, marker: Data("install".utf8))
        var truth: [UInt16: Data] = [:]
        for index in blocks {
            let bytes = Data.random(count: PadGeometry.blockLength)
            truth[index] = bytes
            XCTAssertTrue(lowBook.store(block: index, bytes: bytes))
            XCTAssertTrue(highBook.store(block: index, bytes: bytes))
            XCTAssertTrue(lowBook.markSendUsable(index))
            XCTAssertTrue(highBook.markSendUsable(index))
        }
        return Pair(low: Phone(identity: lo, peerIdentity: hi.publicIdentity, channel: a.id,
                               session: try XCTUnwrap(a.session), book: lowBook),
                    high: Phone(identity: hi, peerIdentity: lo.publicIdentity, channel: b.id,
                                session: try XCTUnwrap(b.session), book: highBook),
                    truth: truth)
    }

    func ref(_ block: UInt16, _ cell: UInt8) -> PadRef { PadRef(block: block, cell: cell)! }

    func accept(_ result: PairSession.OfferResult, file: StaticString = #filePath, line: UInt = #line) throws -> PQAccept {
        guard case .reply(let data) = result else {
            XCTFail("offer ignored", file: file, line: line)
            throw EPTTCore.DecodingError.invalid("offer ignored")
        }
        return try PQAccept(decoding: data)
    }

    func json(_ session: PairSession) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(session)
    }

    /// The offer is ignored through the app's whole path (book lookup included), and neither
    /// the session nor the book has changed.
    func assertIgnored(_ phone: inout Phone, _ offer: PQOffer, now: Date, _ what: String,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try json(phone.session), book = phone.book
        XCTAssertEqual(try phone.receive(offer, now: now), .ignore, what, file: file, line: line)
        XCTAssertEqual(try json(phone.session), before, "session changed: \(what)", file: file, line: line)
        XCTAssertEqual(phone.book, book, "pad changed: \(what)", file: file, line: line)
    }

    func offerTag(_ offer: PQOffer, key: Data, channel: ChannelID, initiator: IdentityID, responder: IdentityID,
                  ref: PadRef) -> Data {
        Poly1305.tag(key: key, message: PadMAC.offerInput(
            channelID: channel, initiatorID: initiator, responderID: responder, offerID: offer.offerID,
            baseEpoch: offer.baseEpoch, kemPublicKey: offer.kemPublicKey, dhPublicKey: offer.dhPublicKey, padRef: ref)!)
    }

    func acceptTag(_ accept: PQAccept, key: Data, channel: ChannelID, initiator: IdentityID, responder: IdentityID,
                   ref: PadRef) -> Data {
        Poly1305.tag(key: key, message: PadMAC.acceptInput(
            channelID: channel, initiatorID: initiator, responderID: responder, offerID: accept.offerID,
            baseEpoch: accept.baseEpoch, kemCiphertext: accept.kemCiphertext, dhPublicKey: accept.dhPublicKey,
            padRef: ref)!)
    }

    /// Whether any eight consecutive bytes of `secret` occur in `json`: raw inside any base64
    /// string of it, or as hex or base64 text.
    func leaks(_ secret: [UInt8], in json: Data) throws -> Bool {
        let text = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        var blobs: [Data] = []
        func walk(_ value: Any) {
            if let s = value as? String, let d = Data(base64Encoded: s) { blobs.append(d) }
            if let a = value as? [Any] { a.forEach(walk) }
            if let d = value as? [String: Any] { d.values.forEach(walk) }
        }
        walk(try JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed]))
        for start in 0 ... secret.count - 8 {
            let window = Data(secret[start ..< start + 8])
            if blobs.contains(where: { $0.range(of: window) != nil }) || text.contains(window.hex)
                || text.contains(window.base64EncodedString().prefix(8)) { return true }
        }
        return false
    }

    // MARK: F1, role confusion, through the ratchet

    /// The blocker of the design review, against the session this time (the book-level search
    /// is PadTests.testKnownKeystreamNeverBecomesAKey). The adversary withheld a pad text whose
    /// plaintext it knows, so it knows that cell's 64 stream bytes. It also holds the epoch-0
    /// keys, so it can deliver any PQ_OFFER it likes. Traces B and C of the review presented the
    /// text cell (or a window of it) as a link cell: `offer_key` would be known keystream, and a
    /// restart would verify. Here no reference reaches those bytes as a key.
    func testKnownKeystreamCannotAuthenticateAnOffer() throws {
        for senderIsLow in [true, false] {
            var p = try pair()
            var sender = senderIsLow ? p.low : p.high, receiver = senderIsLow ? p.high : p.low
            let id = MessageID.random()
            let text = "Leaving now, back at nine. Usual place, usual door. Bring it."
            let withheld = try sender.book.sealText(text, channelID: p.channel, senderID: sender.me, messageID: id,
                                                    timestamp: 1000)
            let textRef = try XCTUnwrap(PadRef(encoded: withheld.prefix(3)))
            XCTAssertEqual(textRef, ref(1, 0))
            let plain = [UInt8(text.utf8.count)] + [UInt8](text.utf8) + [UInt8](repeating: 0, count: 63 - text.utf8.count)
            let stream = zip(withheld.dropFirst(3).prefix(64), plain).map { $0 ^ $1 }
            XCTAssertEqual(stream, Array(p.cell(textRef, ownerIsLow: senderIsLow)[32...]), "the adversary's keystream is right")

            // The adversary's one-time keys, for an offer that claims to come from the sender.
            var forger = sender.session
            let template = try forger.offer(now: t0)
            // As a link cell, the text cell reads mask = mac_key (unknown), offer_key = the first
            // 32 stream bytes (known), accept_key = the last 32 (known).
            let knownOfferKey = Data(stream[0..<32])
            func forged(naming named: PadRef) -> PQOffer {
                var offer = template
                offer.padRef = named
                offer.padTag = offerTag(offer, key: knownOfferKey, channel: p.channel, initiator: sender.me,
                                        responder: receiver.me, ref: named)
                return offer
            }

            // 1. Naming the text cell itself. On the wire that is not an offer at all…
            let direct = forged(naming: textRef)
            XCTAssertThrowsError(try PQOffer(decoding: direct.encoded), "a pad reference into a text block")
            // …the book has no link cell there…
            XCTAssertNil(receiver.book.peerLinkCell(textRef))
            try assertIgnored(&receiver, direct, now: t0, "offer keyed by a text cell")
            // …and a session handed those very bytes as a "link cell" refuses them for what the
            // reference says they are.
            let misread = try XCTUnwrap(PadLinkCell(ref: textRef, bytes: p.cell(textRef, ownerIsLow: senderIsLow)))
            XCTAssertEqual(misread.offerKey, knownOfferKey)
            XCTAssertFalse(PairSession.padOfferVerifies(direct, cell: misread, channelID: p.channel,
                                                        localID: receiver.me, peerID: sender.me))
            let before = try json(receiver.session)
            XCTAssertEqual(try receiver.session.receive(offer: direct, channelID: p.channel, localID: receiver.me,
                                                        peerID: sender.me, padCell: misread, established: true, now: t0),
                           .ignore)
            XCTAssertEqual(try json(receiver.session), before)

            // 2. Naming every link cell there is, and cells that do not exist: the bytes behind
            //    a link reference are never the ones the adversary knows.
            for block in [UInt16(0), 2, 4, 0xFFFE] {
                for cell in [UInt8(0), 1] {
                    try assertIgnored(&receiver, forged(naming: ref(block, cell)), now: t0, "known keystream at \(block).\(cell)")
                }
            }
            XCTAssertNil(PadRef(block: 0, cell: 2), "there is no third cell to name")
            for raw in [Data([0, 0, 2]), Data([0, 1, 2]), Data([0, 0, 0x81]), Data([0, 0, 0xFF])] {
                var records = try TLV.decode(forged(naming: ref(0, 0)).encoded)
                records = records.map { $0.tag == Tag.padRef.rawValue ? TLVRecord(tag: $0.tag, value: raw) : $0 }
                XCTAssertThrowsError(try PQOffer(decoding: TLV.encode(records)), "reference \(raw.hex)")
            }

            // 3. The same for an accept: the "accept key" of the misread cell is known keystream
            //    too. A phone with a pad offer pending takes no accept tagged with it.
            let pending = try receiver.padOffer(now: t0)
            var answerer = sender.session
            guard case .reply(let data) = try answerer.receive(offer: PQOffer(
                offerID: pending.offerID, baseEpoch: pending.baseEpoch, timestamp: pending.timestamp,
                kemPublicKey: pending.kemPublicKey, dhPublicKey: pending.dhPublicKey),
                channelID: p.channel, localID: sender.me, peerID: receiver.me, now: t0) else { return XCTFail("no answer") }
            var fake = try PQAccept(decoding: data)
            let own = try XCTUnwrap(pending.padRef)
            fake.padRef = own
            fake.padTag = acceptTag(fake, key: Data(stream[32..<64]), channel: p.channel, initiator: receiver.me,
                                    responder: sender.me, ref: own)
            let held = try json(receiver.session)
            XCTAssertFalse(try receiver.complete(fake, now: t0))
            XCTAssertEqual(try json(receiver.session), held)
            XCTAssertNotNil(receiver.book.reservedLinkCell(for: pending.offerID), "its cell is untouched")

            // The withheld text, delivered at last, still opens: none of this spent its cell.
            XCTAssertEqual(receiver.book.openText(withheld, channelID: p.channel, senderID: sender.me, messageID: id,
                                                  timestamp: 1000), .opened(text))
            sender.session = forger   // (only to keep the compiler from calling `sender` constant)
            p.truth = [:]
        }
    }

    // MARK: F2, an abandoned offer against the high-water rule

    /// A restart offer the network withheld is a token: its tag is genuine, its cell was never
    /// consumed by the receiver, and its timestamp is outside the tag, so it can be delivered
    /// any later day. §6.2 ends that: the receiver keeps the highest link cell it has accepted
    /// from the peer and refuses every reference at or below it.
    func testAnAbandonedOfferDiesWhenALaterCellIsAccepted() throws {
        for initiatorIsLow in [true, false] {
            var p = try pair()
            var i = initiatorIsLow ? p.low : p.high, r = initiatorIsLow ? p.high : p.low
            // Withheld: the responder never sees it. The initiator gives it up.
            let abandoned = try i.padOffer(now: t0)
            XCTAssertEqual(abandoned.padRef, ref(0, 0))
            XCTAssertEqual(i.session.dropPendingOffer(), abandoned.offerID)
            i.tidy()
            // The next offer takes the next cell, and completes.
            let t1 = t0.addingTimeInterval(hour)
            let next = try i.padOffer(now: t1)
            XCTAssertEqual(next.padRef, ref(0, 1), "link cells are taken upward, never the abandoned one again")
            XCTAssertTrue(try i.complete(try accept(try r.receive(next, now: t1)), now: t1))
            r.session.peerUsed(epoch: 1)
            XCTAssertTrue(r.session.isPadSeeded)

            // Months later. The responder's copy of the abandoned cell was never used: its
            // bytes are all still there, and the old tag is right for them.
            let stored = try XCTUnwrap(PadTests.stored(r.book, block: 0))
            let half = initiatorIsLow ? 0 : PadGeometry.halfLength
            XCTAssertEqual(Array(stored[half ..< half + 96]), p.cell(ref(0, 0), ownerIsLow: initiatorIsLow))
            let bytes = try XCTUnwrap(PadLinkCell(ref: ref(0, 0), bytes: p.cell(ref(0, 0), ownerIsLow: initiatorIsLow)))
            XCTAssertTrue(PairSession.padOfferVerifies(abandoned, cell: bytes, channelID: p.channel, localID: r.me, peerID: i.me),
                          "the token is genuine: only the order rule stands against it")
            // But the book no longer hands that cell out, so the app's check before it would
            // replace the session for a restart fails…
            XCTAssertNil(r.book.peerLinkCell(ref(0, 0)), "at or below the highest cell accepted from this peer")
            var replay = abandoned
            replay.timestamp = currentTimestamp(t0.addingTimeInterval(90 * 24 * hour))
            XCTAssertFalse(PairSession.padOfferVerifies(replay, cell: r.book.peerLinkCell(ref(0, 0)), channelID: p.channel,
                                                        localID: r.me, peerID: i.me))
            // …and so does the session, wherever it stands: on its working epoch, and on a
            // fresh epoch 0 (as if the restart had been let through that far), relaunched or not.
            let later = t0.addingTimeInterval(90 * 24 * hour)
            r.established = true
            try assertIgnored(&r, replay, now: later, "abandoned offer against the working session")
            var restarted = r
            try restarted.startOver(now: later)
            try assertIgnored(&restarted, replay, now: later, "abandoned offer against a session at epoch 0")
            try restarted.relaunch()
            try assertIgnored(&restarted, replay, now: later, "the same after a relaunch")
            XCTAssertEqual(restarted.acceptsTagged[ref(0, 0)], nil, "its accept key never tagged anything")
            // A cell above the mark is still good: the initiator's next restart goes through.
            try i.startOver(now: later)
            let restart = try i.padOffer(now: later)
            XCTAssertEqual(restart.padRef, ref(2, 0))
            XCTAssertTrue(try i.complete(try accept(try restarted.receive(restart, now: later)), now: later))
            XCTAssertEqual(i.session.currentKeys, restarted.session.currentKeys)
            p.truth = [:]
        }
    }

    // MARK: F3 (b), the fork

    /// Before the first pad mix the link runs on keys the adversary of §1 can compute. It
    /// withholds the pad offer and feeds the established responder an ordinary offer from the
    /// same base, to move it to a next epoch of its own making, where the genuine pad offer
    /// (bound to its base epoch) would be stale for ever. The responder does not move, and the
    /// pad offer still lands when it is let through.
    func testAForgedPlainOfferCannotForkAnEstablishedResponder() throws {
        for base in [0, 3] {
            var p = try pair()
            for step in 0..<base {
                let now = t0.addingTimeInterval(Double(step) * 60)
                let offer = try p.low.session.offer(now: now)
                XCTAssertTrue(try p.low.complete(try accept(try p.high.receive(offer, now: now)), now: now))
                p.high.session.peerUsed(epoch: p.low.session.sendEpoch)
            }
            p.low.established = true
            p.high.established = true
            var adversary = p.low.session                     // it has followed the link since pairing
            let t1 = t0.addingTimeInterval(hour)
            let genuine = try p.low.padOffer(now: t1)       // withheld for now

            for attempt in 1...3 {
                var a = adversary
                let forged = try a.offer(now: t1.addingTimeInterval(Double(attempt) * 60))
                XCTAssertNil(forged.padRef)
                XCTAssertEqual(forged.baseEpoch, UInt16(base))
                try assertIgnored(&p.high, forged, now: t1.addingTimeInterval(Double(attempt) * 60),
                                  "forged plain offer from base \(base)")
            }
            // With a pad reference but no way to make the tag, it fares no better.
            var dressed = try adversary.offer(now: t1.addingTimeInterval(300))
            dressed.padRef = ref(0, 0)
            dressed.padTag = Data(repeating: 0, count: 16)
            try assertIgnored(&p.high, dressed, now: t1.addingTimeInterval(300), "forged offer with a zero tag")
            dressed.padTag = genuine.padTag                  // the genuine tag, lifted onto other keys
            try assertIgnored(&p.high, dressed, now: t1.addingTimeInterval(300), "forged offer with a borrowed tag")
            XCTAssertEqual(p.high.session.epoch, UInt16(base))
            XCTAssertNotNil(p.high.book.peerLinkCell(ref(0, 0)), "nothing was spent")

            // The same responder, not established, is protocol 2 and would have moved: the
            // rule is what held it.
            var plainPhone = p.high
            plainPhone.established = false
            var a = adversary
            XCTAssertNotEqual(try plainPhone.receive(try a.offer(now: t1.addingTimeInterval(60)), now: t1.addingTimeInterval(60)),
                              .ignore)

            // The genuine offer, re-sent, completes: no fork.
            let again = try p.low.resend(now: t1.addingTimeInterval(600))
            XCTAssertEqual(again.padTag, genuine.padTag)
            XCTAssertTrue(try p.low.complete(try accept(try p.high.receive(again, now: t1.addingTimeInterval(600))),
                                             now: t1.addingTimeInterval(600)))
            p.high.session.peerUsed(epoch: UInt16(base) + 1)
            XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
            XCTAssertTrue(p.low.session.isPadSeeded)
            XCTAssertTrue(p.high.session.isPadSeeded)
        }
    }

    // MARK: Reflection

    /// A phone's own pad offer, or its own pad accept, sent back to it. A reference always
    /// names a cell of the SENDER's half, so the phone looks it up in the other half, where
    /// other bytes sit; and both identity IDs are under the tag, in order.
    func testAPhonesOwnMessagesReflectedBackAreRefused() throws {
        for reflectToLow in [true, false] {
            var p = try pair()
            var victim = reflectToLow ? p.low : p.high, other = reflectToLow ? p.high : p.low

            // Its own offer, while that offer is pending, and with nothing pending.
            let mine = try victim.padOffer(now: t0)
            XCTAssertEqual(mine.padRef, ref(0, 0))
            XCTAssertNotNil(victim.book.peerLinkCell(ref(0, 0)), "the same name, in the other half: a real, fresh cell")
            for established in [false, true] {
                victim.established = established
                try assertIgnored(&victim, mine, now: t0, "own offer reflected")
                var later = mine
                later.timestamp = currentTimestamp(t0.addingTimeInterval(60))
                try assertIgnored(&victim, later, now: t0.addingTimeInterval(60), "own offer reflected, re-stamped")
            }
            var idle = victim
            XCTAssertEqual(idle.session.dropPendingOffer(), mine.offerID)
            let before = try json(idle.session), book = idle.book
            XCTAssertEqual(try idle.session.receive(offer: mine, channelID: p.channel, localID: idle.me, peerID: idle.peer,
                                                    padCell: idle.book.peerLinkCell(ref(0, 0)), now: t0), .ignore)
            XCTAssertEqual(try json(idle.session), before)
            XCTAssertEqual(idle.book, book)

            // Its own accept. The other phone offers with ITS cell 0.0; the victim loses or has
            // no offer of its own and answers. Then the victim offers again, and its own accept
            // comes back at it, as it was and dressed up as an answer to that new offer.
            var q = try pair()
            var v = reflectToLow ? q.low : q.high, o = reflectToLow ? q.high : q.low
            let theirs = try o.padOffer(now: t0)
            let answer = try accept(try v.receive(theirs, now: t0))
            XCTAssertEqual(answer.padRef, ref(0, 0))
            XCTAssertTrue(try o.complete(answer, now: t0))
            v.session.peerUsed(epoch: 1)
            let own = try v.padOffer(now: t0.addingTimeInterval(60))
            XCTAssertEqual(own.padRef, ref(0, 0), "the victim's own first cell has the same name")
            let cell = try XCTUnwrap(v.book.reservedLinkCell(for: own.offerID))
            let held = try json(v.session)
            var candidates = [answer]
            var dressed = answer
            dressed.offerID = own.offerID
            dressed.baseEpoch = own.baseEpoch
            candidates.append(dressed)
            for candidate in candidates {
                XCTAssertFalse(try v.session.receive(accept: candidate, channelID: q.channel, localID: v.me, peerID: v.peer,
                                                     padCell: cell, established: true, now: t0.addingTimeInterval(60)))
                XCTAssertEqual(try json(v.session), held)
            }
            XCTAssertNotNil(v.book.reservedLinkCell(for: own.offerID))
            other.established = false
            p.truth = [:]
            q.truth = [:]
        }
    }

    // MARK: A cell that is not there

    /// A genuine-looking offer naming a link block the receiver does not hold, or a cell it has
    /// spent: nothing to check it against, so it is ignored (§3), established or not.
    func testAnOfferNamingACellNotHeldOrSpentIsIgnored() throws {
        var p = try pair(blocks: [0, 1])
        var richer = p.low.book                            // the sender believes in a block the receiver lacks
        let extra = Data.random(count: PadGeometry.blockLength)
        XCTAssertTrue(richer.store(block: 2, bytes: extra))
        XCTAssertTrue(richer.markSendUsable(2))
        p.low.book = richer
        // Use up block 0's two cells with offers that are dropped, so the next names block 2.
        for _ in 0..<2 {
            _ = try p.low.padOffer(now: t0)
            p.low.session.dropPendingOffer()
            p.low.tidy()
        }
        let offer = try p.low.padOffer(now: t0)
        XCTAssertEqual(offer.padRef, ref(2, 0))
        XCTAssertFalse(p.high.book.holds(2))
        for established in [false, true] {
            p.high.established = established
            try assertIgnored(&p.high, offer, now: t0, "offer naming a block not held")
        }
        // A spent cell: answered once, the session then lost (a reset), the same offer again.
        var q = try pair()
        let first = try q.low.padOffer(now: t0)
        let reply = try accept(try q.high.receive(first, now: t0))
        try q.high.startOver(now: t0.addingTimeInterval(60))
        XCTAssertFalse(q.high.session.hasAnswered(first.offerID), "the stored accept went with the session")
        try assertIgnored(&q.high, try q.low.resend(now: t0.addingTimeInterval(60)), now: t0.addingTimeInterval(60),
                          "offer naming a spent cell")
        XCTAssertEqual(q.high.acceptsTagged[ref(0, 0)], [Phone.untimed(reply)], "one accept under that key, ever")
    }

    // MARK: One key, one message

    /// A reserved cell after its offer was dropped: zeroed, never issued again, and no accept
    /// can complete anything with it, not the genuine late one and not one dressed up for the
    /// next offer.
    func testAReservedCellIsDeadOnceItsOfferIsDropped() throws {
        var p = try pair()
        let first = try p.low.padOffer(now: t0)
        let kept = try XCTUnwrap(p.low.book.reservedLinkCell(for: first.offerID))    // what a stray copy would hold
        var responder = p.high
        let late = try accept(try responder.receive(first, now: t0))                 // genuine, on its way
        XCTAssertEqual(p.low.session.dropPendingOffer(), first.offerID)
        p.low.tidy()
        XCTAssertNil(p.low.book.reservation)
        XCTAssertNil(p.low.book.reservedLinkCell(for: first.offerID))
        XCTAssertNil(p.low.book.reserveLinkCell(for: first.offerID)?.ref == ref(0, 0) ? 1 : nil,
                     "the old offer ID gets a new cell at best, never the dropped one")
        p.low.book.spendReserved(offerID: first.offerID)                             // (undo that probe)
        XCTAssertEqual(Array(try XCTUnwrap(PadTests.stored(p.low.book, block: 0))[0..<96]), [UInt8](repeating: 0, count: 96))

        // Nothing pending: the late accept completes nothing, with or without the stray cell.
        var before = try json(p.low.session)
        XCTAssertFalse(try p.low.complete(late, now: t0))
        XCTAssertFalse(try p.low.session.receive(accept: late, channelID: p.channel, localID: p.low.me, peerID: p.high.me,
                                                 padCell: kept, now: t0))
        XCTAssertEqual(try json(p.low.session), before)

        // A new offer pending, with the next cell.
        let second = try p.low.padOffer(now: t0.addingTimeInterval(60))
        XCTAssertNotEqual(second.padRef, first.padRef)
        let current = try XCTUnwrap(p.low.book.reservedLinkCell(for: second.offerID))
        before = try json(p.low.session)
        var dressed = late
        dressed.offerID = second.offerID
        var renamed = dressed
        renamed.padRef = second.padRef
        for (what, candidate, cell) in [("the late accept", late, current), ("the late accept, stray cell", late, kept),
                                        ("re-addressed to the new offer", dressed, current),
                                        ("re-addressed, stray cell", dressed, kept),
                                        ("re-addressed and renamed", renamed, current),
                                        ("re-addressed and renamed, stray cell", renamed, kept)] {
            XCTAssertFalse(try p.low.session.receive(accept: candidate, channelID: p.channel, localID: p.low.me,
                                                     peerID: p.high.me, padCell: cell, established: true,
                                                     now: t0.addingTimeInterval(60)), what)
            XCTAssertEqual(try json(p.low.session), before, what)
        }
        // The new offer's own answer completes it.
        XCTAssertTrue(try p.low.complete(try accept(try p.high.receive(second, now: t0.addingTimeInterval(60))),
                                         now: t0.addingTimeInterval(60)))
        // Each offer tagged its own cell exactly once. The first offer's cell (0.0) was dropped
        // and never reused; the second offer landed past the probe, which spent 0.1 without
        // making an offer, so 0.1 carries no offer at all.
        XCTAssertEqual(p.low.offersTagged[ref(0, 0)]?.count, 1)
        XCTAssertEqual(p.low.offersTagged[try XCTUnwrap(second.padRef)]?.count, 1)
        XCTAssertNil(p.low.offersTagged[ref(0, 1)])
    }

    /// Everything a pair goes through in a long life: re-sends, a lost accept and a step-back,
    /// offers that cross, resets on either side, a responder that lost its stored accept, late
    /// and re-stamped copies of every offer ever made, relaunches in between. At the end no
    /// offer key has tagged two different offers, and no accept key two different accepts.
    func testNoLinkKeyEverTagsTwoMessages() throws {
        var p = try pair(blocks: [0, 1, 2, 3, 4, 5, 6, 7])
        var everOffered: [(fromLow: Bool, offer: PQOffer)] = []
        var clock = t0
        func tick(_ seconds: TimeInterval = 60) -> Date { clock = clock.addingTimeInterval(seconds); return clock }

        // Every offer ever made, stamped now, at both phones. Whatever they do with them, the
        // tally at the end must hold. (An answer to a replay is allowed where the offer was
        // never answered and nothing later was accepted; a second accept under one key never.)
        func replayEverything(_ p: inout Pair) throws {
            let now = tick()
            for entry in everOffered {
                var copy = entry.offer
                copy.timestamp = currentTimestamp(now)
                if entry.fromLow {
                    var probe = p.high                      // on a copy: a replay must not derail the script
                    _ = try? probe.receive(copy, now: now)
                    p.high.acceptsTagged.merge(probe.acceptsTagged) { $0.union($1) }
                    var mirror = p.low                      // and reflected at its own sender
                    XCTAssertEqual(try mirror.receive(copy, now: now), mirror.session.hasAnswered(copy.offerID) ? .ignore : .ignore)
                } else {
                    var probe = p.low
                    _ = try? probe.receive(copy, now: now)
                    p.low.acceptsTagged.merge(probe.acceptsTagged) { $0.union($1) }
                    var mirror = p.high
                    XCTAssertEqual(try mirror.receive(copy, now: now), .ignore)
                }
            }
        }

        // 1. The low phone's first mix, re-sent three times; the accept is lost every time.
        let o1 = try p.low.padOffer(now: tick())
        everOffered.append((true, o1))
        let a1 = try accept(try p.high.receive(o1, now: clock))
        for _ in 0..<3 {
            let again = try p.low.resend(now: tick(8))
            let repeated = try accept(try p.high.receive(again, now: clock))
            XCTAssertEqual(Phone.untimed(repeated), Phone.untimed(a1), "the stored accept, not a new one")
        }
        try p.high.relaunch()
        try replayEverything(&p)
        // 2. The low phone gives up and offers again from the same base: a step-back.
        p.low.session.dropPendingOffer()
        p.low.tidy()
        let o2 = try p.low.padOffer(now: tick(600))
        everOffered.append((true, o2))
        XCTAssertEqual(o2.padRef, ref(0, 1))
        let a2 = try accept(try p.high.receive(o2, now: clock))
        XCTAssertNotEqual(Phone.untimed(a2), Phone.untimed(a1))
        try replayEverything(&p)                            // o1 again, while the answer to o2 is unconfirmed
        XCTAssertTrue(try p.low.complete(a2, now: tick()))
        p.high.session.peerUsed(epoch: 1)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        try replayEverything(&p)

        // 3. Offers that cross from epoch 1: the high phone's loses and is dropped.
        let o3 = try p.low.padOffer(now: tick()), o4 = try p.high.padOffer(now: clock)
        everOffered.append((true, o3))
        everOffered.append((false, o4))
        XCTAssertEqual(try p.low.receive(o4, now: clock), .ignore)
        let a3 = try accept(try p.high.receive(o3, now: clock))
        try p.low.relaunch()
        XCTAssertTrue(try p.low.complete(a3, now: tick()))
        p.high.session.peerUsed(epoch: 2)
        try replayEverything(&p)

        // 4. The high phone resets the link. Its restart offer is answered; then the low phone
        //    loses its session (and with it the stored accept) and is offered the same again.
        try p.high.startOver(now: tick(hour))
        let o5 = try p.high.padOffer(now: clock)
        everOffered.append((false, o5))
        try p.low.startOver(now: clock)
        _ = try accept(try p.low.receive(o5, now: clock))
        try p.low.startOver(now: tick())
        XCTAssertEqual(try p.low.receive(try p.high.resend(now: clock), now: clock), .ignore,
                       "its cell is spent: there is nothing to answer it with a second time")
        try replayEverything(&p)
        // 5. So the low phone restarts instead, twice over (the first is dropped by a reset).
        let o6 = try p.low.padOffer(now: tick())
        everOffered.append((true, o6))
        try p.low.startOver(now: tick())
        let o7 = try p.low.padOffer(now: tick())
        everOffered.append((true, o7))
        XCTAssertGreaterThan(try XCTUnwrap(o7.padRef), try XCTUnwrap(o6.padRef))
        try p.high.startOver(now: clock)
        try p.high.relaunch()
        XCTAssertTrue(try p.low.complete(try accept(try p.high.receive(o7, now: clock)), now: tick()))
        p.high.session.peerUsed(epoch: 1)
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        try replayEverything(&p)
        try p.low.relaunch()
        try p.high.relaunch()
        try replayEverything(&p)

        // The tally.
        XCTAssertEqual(everOffered.count, 7)
        for phone in [p.low, p.high] {
            XCTAssertFalse(phone.offersTagged.isEmpty)
            for (cell, offers) in phone.offersTagged {
                XCTAssertEqual(offers.count, 1, "offer key of \(cell) tagged \(offers.count) different offers")
            }
            for (cell, accepts) in phone.acceptsTagged {
                XCTAssertEqual(accepts.count, 1, "accept key of \(cell) tagged \(accepts.count) different accepts")
            }
        }
        // Each phone used its own cells strictly upward, one per offer made.
        XCTAssertEqual(p.low.offersTagged.keys.sorted(), [ref(0, 0), ref(0, 1), ref(2, 0), ref(2, 1), ref(4, 0)])
        XCTAssertEqual(p.high.offersTagged.keys.sorted(), [ref(0, 0), ref(0, 1)])
        // And the session still follows the genuine link, not a replay.
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        XCTAssertTrue(p.low.session.isPadSeeded)
        XCTAssertTrue(p.high.session.isPadSeeded)
    }

    /// The session itself never makes a second offer with a cell whose offer key tagged the
    /// offer it still holds. No honest sequence leaves a pending offer behind on another epoch;
    /// state put together from two sources can (here: the pending offer's base epoch edited).
    func testAPadOfferIsNotMadeTwiceWithOneCell() throws {
        var p = try pair()
        let offer = try p.low.padOffer(now: t0)
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: offer.offerID))
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: try json(p.low.session)) as? [String: Any])
        var pending = try XCTUnwrap(state["pending"] as? [String: Any])
        pending["baseEpoch"] = 9
        state["pending"] = pending
        var odd = try JSONDecoder().decode(PairSession.self, from: JSONSerialization.data(withJSONObject: state))
        XCTAssertEqual(odd.pendingPadRef, cell.ref)
        let before = try json(odd)
        XCTAssertThrowsError(try odd.padOffer(offerID: offer.offerID, cell: cell, channelID: p.channel, localID: p.low.me,
                                              peerID: p.high.me, now: t0)) {
            XCTAssertEqual($0 as? SessionError, .padCellUnusable)
        }
        XCTAssertThrowsError(try odd.padOffer(offerID: .random(), cell: cell, channelID: p.channel, localID: p.low.me,
                                              peerID: p.high.me, now: t0))
        XCTAssertEqual(try json(odd), before, "nothing was made, nothing replaced")
        // Another cell is fine: the stale offer is replaced as protocol 2 replaces one.
        let other = try XCTUnwrap(PadLinkCell(ref: ref(0, 1), bytes: p.cell(ref(0, 1), ownerIsLow: true)))
        let made = try odd.padOffer(offerID: .random(), cell: other, channelID: p.channel, localID: p.low.me,
                                    peerID: p.high.me, now: t0)
        XCTAssertEqual(made.padRef, ref(0, 1))
        XCTAssertEqual(made.baseEpoch, 0)
    }

    // MARK: Nothing secret in anything Codable

    /// Every Codable type that can end up in the app's state file, on the Apple Watch or in the
    /// notification extension, written out in the middle of pad exchanges and searched for any
    /// eight bytes of any cell either phone holds. Only the pad book may contain them, and the
    /// types that carry cell bytes in memory cannot be encoded at all.
    func testNoPadBytesInAnythingThatIsSavedOrSynced() throws {
        var p = try pair()
        // Low: completed one pad mix, has another pad offer pending. High: holds the stored
        // accept of the first and has answered nothing else.
        let first = try p.low.padOffer(now: t0)
        XCTAssertTrue(try p.low.complete(try accept(try p.high.receive(first, now: t0)), now: t0))
        p.high.session.peerUsed(epoch: 1)
        let second = try p.low.padOffer(now: t0.addingTimeInterval(60))
        let third = try p.high.padOffer(now: t0.addingTimeInterval(60))
        XCTAssertNotNil(second.padTag)
        XCTAssertNotNil(third.padTag)

        var documents: [(String, Data)] = []
        let encoder = JSONEncoder()
        for phone in [p.low, p.high] {
            var channel = try Channel.direct(local: phone.identity, peer: phone.peerIdentity, name: "peer")
            channel.apply(session: phone.session)
            documents.append(("Channel", try encoder.encode(channel)))
            documents.append(("PairSession", try encoder.encode(phone.session)))
            documents.append(("EpochKeys", try encoder.encode(phone.session.currentKeys)))
            documents.append(("PadReservation", try encoder.encode(try XCTUnwrap(phone.book.reservation))))
            documents.append(("PadCounts", try encoder.encode(phone.book.counts)))
            documents.append(("PadRef", try encoder.encode(try XCTUnwrap(phone.session.pendingPadRef))))
            documents.append(("description", try encoder.encode([String(describing: phone.book), String(reflecting: phone.book),
                                                                 String(describing: phone.session)])))
        }
        // Every cell of every block, as made: spent or not, whoever owns it.
        var cells: [[UInt8]] = []
        for index in p.truth.keys {
            for cell in [UInt8(0), 1] {
                cells.append(p.cell(ref(index, cell), ownerIsLow: true))
                cells.append(p.cell(ref(index, cell), ownerIsLow: false))
            }
        }
        XCTAssertEqual(cells.count, 16)
        for (what, document) in documents {
            for cell in cells { XCTAssertFalse(try leaks(cell, in: document), "\(what) holds pad bytes") }
        }
        // The search finds what is there: the pad file does hold them, and the session its tag.
        XCTAssertTrue(try leaks(p.cell(ref(2, 0), ownerIsLow: true), in: try encoder.encode(p.low.book)))
        XCTAssertTrue(try leaks([UInt8](try XCTUnwrap(second.padTag)), in: try encoder.encode(p.low.session)))

        // Types that hold cell bytes, or carry messages, cannot be written by accident.
        let cell = try XCTUnwrap(p.low.book.reservedLinkCell(for: second.offerID))
        XCTAssertFalse((cell as Any) is Encodable, "PadLinkCell must not be Encodable")
        XCTAssertFalse((second as Any) is Encodable)
        XCTAssertFalse((CallAlert(name: "x", timestamp: 1) as Any) is Encodable)
        XCTAssertFalse((PadTextResult.opened("x") as Any) is Encodable)
        var printed = ""
        dump(cell, to: &printed)
        print(cell, String(reflecting: cell), to: &printed)
        for part in [cell.mask, cell.offerKey, cell.acceptKey] {
            XCTAssertFalse(printed.contains(part.hex))
            XCTAssertFalse(printed.contains(part.base64EncodedString()))
            XCTAssertFalse(printed.contains("\(part[0]), \(part[1]), \(part[2]), \(part[3])"))
        }
    }

    // MARK: State from before Padlink

    struct Legacy: Decodable {
        let channel_id: String, initiator_id: String, responder_id: String, offer: String, accept: String
    }

    /// Sessions exactly as the build before Padlink saved them (Fixtures/session_before_padlink.json,
    /// written by that build's own encoder: an initiator with an offer pending, a responder with
    /// a stored accept and a root to step back to, and a fresh one). They load, say nothing of a
    /// pad, write back the very fields they came with, and carry on to complete their rekey.
    func testSessionsSavedBeforePadlinkLoadAndCarryOn() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "session_before_padlink", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let meta = try JSONDecoder().decode(Legacy.self, from: data)
        let channel = try ChannelID(bytes: try XCTUnwrap(Data(hex: meta.channel_id)))
        let initiatorID = try IdentityID(bytes: try XCTUnwrap(Data(hex: meta.initiator_id)))
        let responderID = try IdentityID(bytes: try XCTUnwrap(Data(hex: meta.responder_id)))

        func keys(_ value: Any, _ path: String = "") -> Set<String> {
            if let d = value as? [String: Any] { return Set(d.flatMap { [path + $0.key] + keys($0.value, path + $0.key + ".") }) }
            if let a = value as? [Any] { return Set(a.flatMap { keys($0, path) }) }
            return []
        }
        var loaded: [String: PairSession] = [:]
        for name in ["initiator", "responder", "fresh"] {
            let saved = try JSONSerialization.data(withJSONObject: try XCTUnwrap(object[name]))
            let session = try JSONDecoder().decode(PairSession.self, from: saved)
            XCTAssertNil(session.padEpoch, name)
            XCTAssertFalse(session.isPadSeeded, name)
            XCTAssertFalse(session.hasPendingPadOffer, name)
            XCTAssertNil(session.pendingPadRef, name)
            XCTAssertNil(session.answeredPadRef, name)
            // What this build writes for it names exactly the fields the old build wrote: an
            // older build (an Apple Watch not yet updated) reads it back unchanged.
            let rewritten = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(session))
            XCTAssertEqual(keys(rewritten), keys(try XCTUnwrap(object[name])), name)
            XCTAssertEqual(try JSONDecoder().decode(PairSession.self, from: try JSONEncoder().encode(session)), session)
            loaded[name] = session
        }
        var initiator = try XCTUnwrap(loaded["initiator"]), responder = try XCTUnwrap(loaded["responder"])
        XCTAssertEqual(initiator.epoch, 1)
        XCTAssertTrue(initiator.hasPendingOffer)
        XCTAssertEqual(responder.epoch, 2)
        XCTAssertEqual(responder.sendEpoch, 1)

        // The pending offer is re-sent as the old build made it, without pad fields…
        let now = Date(timeIntervalSince1970: 1_800_000_200)
        let saved = try PQOffer(decoding: try XCTUnwrap(Data(hex: meta.offer)))
        let offer = try initiator.offer(now: now)
        XCTAssertEqual(offer.offerID, saved.offerID)
        XCTAssertEqual(offer.kemPublicKey, saved.kemPublicKey)
        XCTAssertEqual(offer.dhPublicKey, saved.dhPublicKey)
        XCTAssertNil(offer.padRef)
        XCTAssertFalse(try TLV.decode(offer.encoded).contains { $0.tag >= 0x58 && $0.tag <= 0x5A })
        // …the stored accept is sent again, the same but for its time…
        XCTAssertTrue(responder.hasAnswered(offer.offerID))
        guard case .reply(let again) = try responder.receive(offer: offer, channelID: channel, localID: responderID,
                                                             peerID: initiatorID, now: now) else { return XCTFail("ignored") }
        var expected = try PQAccept(decoding: try XCTUnwrap(Data(hex: meta.accept)))
        expected.timestamp = currentTimestamp(now)
        XCTAssertEqual(again, expected.encoded)
        XCTAssertNil(try PQAccept(decoding: again).padRef)
        // …and the exchange completes to the root the old responder derived.
        XCTAssertTrue(try initiator.receive(accept: try PQAccept(decoding: again), channelID: channel, localID: initiatorID,
                                            peerID: responderID, now: now))
        responder.peerUsed(epoch: 2)
        XCTAssertEqual(initiator.epoch, 2)
        XCTAssertEqual(initiator.currentKeys.channelKey, responder.currentKeys.channelKey)
        XCTAssertEqual(initiator.currentKeys.burstSecret, responder.currentKeys.burstSecret)
        XCTAssertNil(initiator.padEpoch)
        XCTAssertFalse(responder.isPadSeeded)
    }

    // MARK: Inputs that are not what they should be

    /// Slices of larger buffers (their first index is not zero) are read by position in the
    /// slice, never by absolute index: every entry point that takes bytes from outside gives
    /// the same answer for a slice as for a copy.
    func testSlicedInputsAreReadFromTheirOwnStart() throws {
        var p = try pair()
        func sliced(_ data: Data) -> Data {
            let padded = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE]) + data + Data([0x11, 0x22])
            let slice = padded[5 ..< 5 + data.count]
            XCTAssertNotEqual(slice.startIndex, 0)
            return slice
        }
        // References.
        XCTAssertEqual(PadRef(encoded: sliced(Data([0x12, 0x34, 1]))), ref(0x1234, 1))
        XCTAssertNil(PadRef(encoded: sliced(Data([0x12, 0x34, 2]))))
        // Poly1305.
        let key = Data.random(count: 32), message = Data.random(count: 133)
        let tag = Poly1305.tag(key: key, message: message)
        XCTAssertEqual(Poly1305.tag(key: sliced(key), message: sliced(message)), tag)
        XCTAssertTrue(Poly1305.verify(tag: sliced(tag), key: sliced(key), message: sliced(message)))
        XCTAssertFalse(Poly1305.verify(tag: sliced(tag), key: sliced(Data(count: 32)), message: sliced(message)))
        XCTAssertTrue(Poly1305.tagsMatch(sliced(tag), tag))
        // A block stored from a slice is the block.
        var book = PadBook(localIsLow: false, marker: sliced(Data("install".utf8)))
        let block = Data.random(count: PadGeometry.blockLength)
        XCTAssertTrue(book.store(block: 0, bytes: sliced(block), digest: sliced(Data(repeating: 7, count: 8))))
        XCTAssertEqual(PadTests.stored(book, block: 0), [UInt8](block))
        XCTAssertEqual(book.peerLinkCell(ref(0, 1))?.offerKey, block[96 + 32 ..< 96 + 64])
        XCTAssertEqual(book.digest(of: 0), Data(repeating: 7, count: 8))
        // A pad text, opened from a slice; and wrong lengths from slices are still wrong.
        let id = MessageID.random()
        let sealed = try p.low.book.sealText("hello", channelID: p.channel, senderID: p.low.me, messageID: id, timestamp: 5)
        var copy = p.high.book
        XCTAssertEqual(copy.openText(sliced(sealed).dropLast(), channelID: p.channel, senderID: p.low.me, messageID: id,
                                     timestamp: 5), .failed)
        XCTAssertEqual(copy, p.high.book)
        XCTAssertEqual(p.high.book.openText(sliced(sealed), channelID: p.channel, senderID: p.low.me, messageID: id,
                                            timestamp: 5), .opened("hello"))
        // An offer and its accept, decoded from slices, complete the exchange.
        let offer = try p.low.padOffer(now: t0)
        let received = try PQOffer(decoding: sliced(offer.encoded))
        XCTAssertEqual(received, offer)
        let reply = try accept(try p.high.receive(received, now: t0))
        XCTAssertTrue(try p.low.complete(try PQAccept(decoding: sliced(reply.encoded)), now: t0))
        XCTAssertEqual(p.low.session.currentKeys, p.high.session.currentKeys)
        // The block digest of a slice.
        XCTAssertEqual(PadBlockDigest.compute(cardLow: sliced(Data("a".utf8)), cardHigh: sliced(Data("b".utf8)), index: 3,
                                              block: sliced(block)),
                       PadBlockDigest.compute(cardLow: Data("a".utf8), cardHigh: Data("b".utf8), index: 3, block: block))
    }

    /// An ID read back from stored state is not built by its checked initialiser. A MAC input
    /// is made only from fields of the exact lengths, so that no field can slide into the next.
    func testMACInputsRefuseIDsOfTheWrongLength() throws {
        func decoded<T: Decodable>(_ type: T.Type, bytes: Int) throws -> T {
            try JSONDecoder().decode(type, from: try JSONEncoder().encode(["bytes": Data(repeating: 3, count: bytes)]))
        }
        let channel = ChannelID.random(), id = MessageID.random()
        let a = try IdentityID(bytes: .random(count: 16)), b = try IdentityID(bytes: .random(count: 16))
        let kem = Data(count: PQKEM.publicKeyLength), dh = Data(count: 32), ct = Data(count: 64)
        let r = ref(0, 0), t = ref(1, 0)
        XCTAssertEqual(PadMAC.offerInput(channelID: channel, initiatorID: a, responderID: b, offerID: id, baseEpoch: 0,
                                         kemPublicKey: kem, dhPublicKey: dh, padRef: r)?.count, 1679)
        XCTAssertEqual(PadMAC.acceptInput(channelID: channel, initiatorID: a, responderID: b, offerID: id, baseEpoch: 0,
                                          kemCiphertext: kem, dhPublicKey: dh, padRef: r)?.count, 1680)
        XCTAssertEqual(PadMAC.textInput(channelID: channel, senderID: a, messageID: id, padRef: t, timestamp: 0,
                                        ciphertext: ct)?.count, 132)
        for wrong in [0, 15, 17] {
            let badID = try decoded(IdentityID.self, bytes: wrong), badChannel = try decoded(ChannelID.self, bytes: wrong)
            let badMessage = try decoded(MessageID.self, bytes: wrong == 0 ? 0 : wrong - 8)
            XCTAssertNotEqual(badMessage.bytes.count, 8)
            for (c, i, j, m) in [(badChannel, a, b, id), (channel, badID, b, id), (channel, a, badID, id), (channel, a, b, badMessage)] {
                XCTAssertNil(PadMAC.offerInput(channelID: c, initiatorID: i, responderID: j, offerID: m, baseEpoch: 0,
                                               kemPublicKey: kem, dhPublicKey: dh, padRef: r))
                XCTAssertNil(PadMAC.acceptInput(channelID: c, initiatorID: i, responderID: j, offerID: m, baseEpoch: 0,
                                                kemCiphertext: kem, dhPublicKey: dh, padRef: r))
            }
            // textInput has no responder field, so only its own fields (channel, sender, message)
            // can make it refuse; a bad responder alone is nothing to it.
            for (c, s, m) in [(badChannel, a, id), (channel, badID, id), (channel, a, badMessage)] {
                XCTAssertNil(PadMAC.textInput(channelID: c, senderID: s, messageID: m, padRef: t, timestamp: 0, ciphertext: ct))
            }
        }
        // And through the book: a text is neither sealed nor opened under such an ID.
        var p = try pair()
        let short = try decoded(IdentityID.self, bytes: 15)
        let before = p.low.book
        XCTAssertThrowsError(try p.low.book.sealText("x", channelID: p.channel, senderID: short, messageID: id, timestamp: 1))
        XCTAssertEqual(p.low.book, before, "no cell was spent on a text that could not be sealed")
        let sealed = try p.low.book.sealText("x", channelID: p.channel, senderID: p.low.me, messageID: id, timestamp: 1)
        let untouched = p.high.book
        XCTAssertEqual(p.high.book.openText(sealed, channelID: p.channel, senderID: short, messageID: id, timestamp: 1), .failed)
        XCTAssertEqual(p.high.book, untouched)
    }
}
