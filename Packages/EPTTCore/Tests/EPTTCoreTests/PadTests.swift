import XCTest
@testable import EPTTCore

// Padlink 1 (docs/PADLINK.md): the one-time authenticator, the pad book and pad-sealed text.
// Every rule of the specification that says "refuses", "never" or "only if" has a test here that
// fails when the rule is taken out.

// MARK: - Poly1305

final class Poly1305Tests: XCTestCase {
    private struct Vector: Decodable { let name, key, message, tag: String }
    private struct File: Decodable { let vectors: [Vector] }

    private func vectors() throws -> [(name: String, key: Data, message: Data, tag: Data)] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "poly1305_vectors", withExtension: "json",
                                                  subdirectory: "Fixtures"))
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).vectors.map {
            ($0.name, try XCTUnwrap(Data(hex: $0.key)), try XCTUnwrap(Data(hex: $0.message)), try XCTUnwrap(Data(hex: $0.tag)))
        }
    }

    /// RFC 8439 §2.5.2 and A.3, block-boundary lengths, the sizes Padlink uses, extreme keys:
    /// all from OpenSSL.
    func testEveryVector() throws {
        let all = try vectors()
        XCTAssertGreaterThanOrEqual(all.count, 30)
        XCTAssertTrue(all.contains { $0.name == "rfc8439-2.5.2" })
        for v in all {
            XCTAssertEqual(Poly1305.tag(key: v.key, message: v.message), v.tag, v.name)
            // A slice with a non-zero start index gives the same tag.
            let padded = Data([0xEE, 0xEE]) + v.message, paddedKey = Data([0xEE]) + v.key
            XCTAssertEqual(Poly1305.tag(key: paddedKey.dropFirst(), message: padded.dropFirst(2)), v.tag, v.name)
            let zeroKey = !v.key.contains { $0 != 0 }
            XCTAssertEqual(Poly1305.verify(tag: v.tag, key: v.key, message: v.message), !zeroKey, v.name)
        }
    }

    /// A spent cell is all zero, and Poly1305 with a zero key gives the tag 0 for every message:
    /// the correct tag must still not verify.
    func testZeroKeyNeverVerifies() {
        let zeroKey = Data(count: 32)
        var rng = SplitMix64(seed: 1)
        for length in [0, 1, 16, 132, 1679, 1680] {
            let message = Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
            let tag = Poly1305.tag(key: zeroKey, message: message)
            XCTAssertEqual(tag, Data(count: 16), "the tag a zero key gives is zero")
            XCTAssertFalse(Poly1305.verify(tag: tag, key: zeroKey, message: message))
        }
    }

    func testWrongLengthsNeverVerify() {
        let key = Data(repeating: 7, count: 32), message = Data("hello".utf8)
        let tag = Poly1305.tag(key: key, message: message)
        XCTAssertTrue(Poly1305.verify(tag: tag, key: key, message: message))
        XCTAssertFalse(Poly1305.verify(tag: tag.dropLast(), key: key, message: message))
        XCTAssertFalse(Poly1305.verify(tag: tag + [0], key: key, message: message))
        XCTAssertFalse(Poly1305.verify(tag: Data(), key: key, message: message))
        XCTAssertFalse(Poly1305.verify(tag: tag, key: key.dropLast(), message: message))
        XCTAssertFalse(Poly1305.verify(tag: tag, key: key + [7], message: message))
        XCTAssertFalse(Poly1305.verify(tag: tag, key: Data(), message: message))
        XCTAssertFalse(Poly1305.tagsMatch(tag, tag.dropLast()))
    }

    func testEmptyMessage() {
        var rng = SplitMix64(seed: 2)
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
        let tag = Poly1305.tag(key: key, message: Data())
        XCTAssertEqual(tag, key.suffix(16), "with nothing to hash the tag is s")
        XCTAssertTrue(Poly1305.verify(tag: tag, key: key, message: Data()))
        XCTAssertFalse(Poly1305.verify(tag: tag, key: key, message: Data([0])))
    }

    /// One flipped bit anywhere in the tag or the message, or in any key bit that Poly1305
    /// uses, makes verification fail. (RFC 8439 clears 22 bits of r: those are not key bits.)
    func testOneFlippedBitFails() {
        var rng = SplitMix64(seed: 3)
        func isClamped(bit: Int) -> Bool {
            let byte = bit / 8, inByte = bit % 8
            if [3, 7, 11, 15].contains(byte) { return inByte >= 4 }
            if [4, 8, 12].contains(byte) { return inByte < 2 }
            return false
        }
        for length in [1, 16, 47, 132] {
            let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
            let message = Data((0..<length).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
            let tag = Poly1305.tag(key: key, message: message)
            XCTAssertTrue(Poly1305.verify(tag: tag, key: key, message: message))
            for bit in 0..<128 {
                var t = tag; t[bit / 8] ^= 1 << UInt8(bit % 8)
                XCTAssertFalse(Poly1305.verify(tag: t, key: key, message: message), "tag bit \(bit)")
            }
            for bit in 0..<256 {
                var k = key; k[bit / 8] ^= 1 << UInt8(bit % 8)
                XCTAssertEqual(Poly1305.verify(tag: tag, key: k, message: message), isClamped(bit: bit), "key bit \(bit)")
            }
            for bit in 0..<(length * 8) {
                var m = message; m[bit / 8] ^= 1 << UInt8(bit % 8)
                XCTAssertFalse(Poly1305.verify(tag: tag, key: key, message: m), "message bit \(bit)")
            }
        }
    }
}

// MARK: - The pad book

final class PadTests: XCTestCase {
    // MARK: Helpers

    static func bytes(_ count: Int, _ rng: inout SplitMix64) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    /// Two phones' identities and their direct channel, the low one first.
    struct Parties {
        let low: IdentityID, high: IdentityID, channel: ChannelID

        init(_ rng: inout SplitMix64) {
            let a = try! IdentityID(bytes: PadTests.bytes(16, &rng)), b = try! IdentityID(bytes: PadTests.bytes(16, &rng))
            (low, high) = a < b ? (a, b) : (b, a)
            channel = ChannelKeys.directChannelID(a, b)
        }

        func id(low isLow: Bool) -> IdentityID { isLow ? low : high }
    }

    /// The two books of one pair, holding the same confirmed blocks, and the blocks' true bytes.
    struct Books {
        var low = PadBook(localIsLow: true, marker: Data("marker".utf8))
        var high = PadBook(localIsLow: false, marker: Data("marker".utf8))
        var truth: [UInt16: Data] = [:]

        init(blocks: [UInt16], sendUsable: Bool = true, _ rng: inout SplitMix64) {
            for index in blocks {
                let bytes = PadTests.bytes(PadGeometry.blockLength, &rng)
                truth[index] = bytes
                XCTAssertTrue(low.store(block: index, bytes: bytes))
                XCTAssertTrue(high.store(block: index, bytes: bytes))
                if sendUsable {
                    XCTAssertTrue(low.markSendUsable(index))
                    XCTAssertTrue(high.markSendUsable(index))
                }
            }
        }

        /// The true 96 bytes of a cell of the low or the high phone's half.
        func cell(_ ref: PadRef, ownerIsLow: Bool) -> [UInt8] {
            let start = (ownerIsLow ? 0 : PadGeometry.halfLength) + Int(ref.cell) * PadGeometry.cellLength
            return [UInt8](truth[ref.block]!)[start ..< start + PadGeometry.cellLength].map { $0 }
        }
    }

    static func ref(_ block: UInt16, _ cell: UInt8) -> PadRef { PadRef(block: block, cell: cell)! }

    static func encode(_ book: PadBook) -> Data { try! JSONEncoder().encode(book) }
    static func decode(_ data: Data) -> PadBook { try! JSONDecoder().decode(PadBook.self, from: data) }

    /// Whether `secret` occurs in the book as it would be written to disk: raw inside any
    /// base64 string of the JSON, or as hex or base64 text.
    static func leaks(_ secret: [UInt8], in book: PadBook) -> Bool {
        let json = encode(book), needle = Data(secret)
        let text = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        if text.contains(needle.hex) || text.contains(needle.base64EncodedString()) { return true }
        var found = false
        func walk(_ value: Any) {
            if let s = value as? String, let d = Data(base64Encoded: s), d.range(of: needle) != nil { found = true }
            if let a = value as? [Any] { a.forEach(walk) }
            if let d = value as? [String: Any] { d.values.forEach(walk) }
        }
        walk(try! JSONSerialization.jsonObject(with: json))
        return found
    }

    /// A block's 384 bytes as the book would write them.
    static func stored(_ book: PadBook, block index: UInt16) -> [UInt8]? {
        let object = try! JSONSerialization.jsonObject(with: encode(book)) as! [String: Any]
        for block in object["blocks"] as! [[String: Any]] where (block["index"] as! NSNumber).uint16Value == index {
            return [UInt8](Data(base64Encoded: block["bytes"] as! String)!)
        }
        return nil
    }

    /// A pad text sealed by hand from a cell's true bytes, with any 64-byte plaintext: what a
    /// sender that skips the rules (or anyone holding the cell) could put on the wire.
    static func craft(ref: PadRef, cell: [UInt8], plain: [UInt8], p: Parties, senderIsLow: Bool, messageID: MessageID,
                      timestamp: UInt64) -> Data {
        precondition(cell.count == 96 && plain.count == 64)
        let ct = Data(zip(plain, cell[32...]).map { $0 ^ $1 })
        let input = PadMAC.textInput(channelID: p.channel, senderID: p.id(low: senderIsLow), messageID: messageID, padRef: ref,
                                     timestamp: timestamp, ciphertext: ct)!
        return ref.encoded + ct + Poly1305.tag(key: Data(cell[..<32]), message: input)
    }

    static func plain(_ text: [UInt8]) -> [UInt8] {
        [UInt8(text.count)] + text + [UInt8](repeating: 0, count: 63 - text.count)
    }

    // MARK: References and kinds

    func testReferenceEncoding() throws {
        let ref = try XCTUnwrap(PadRef(block: 0x1234, cell: 1))
        XCTAssertEqual(ref.encoded, Data([0x12, 0x34, 0x01]))
        XCTAssertEqual(PadRef(encoded: Data([0x12, 0x34, 0x01])), ref)
        XCTAssertEqual(PadRef(encoded: (Data([0xAA]) + ref.encoded).dropFirst()), ref, "a slice decodes the same")
        // Wrong length, or a cell that does not exist.
        for bad in [Data(), Data([0]), Data([0, 0]), Data([0, 0, 0, 0]), Data([0, 0, 2]), Data([0, 1, 0xFF])] {
            XCTAssertNil(PadRef(encoded: bad), bad.hex)
        }
        XCTAssertNil(PadRef(block: 0, cell: 2))
        XCTAssertNil(PadRef(block: 0, cell: 255))
        // Ordered by (block, cell).
        let ordered = [Self.ref(0, 0), Self.ref(0, 1), Self.ref(1, 0), Self.ref(2, 0), Self.ref(0x100, 0), Self.ref(0xFFFF, 1)]
        XCTAssertEqual(ordered.shuffled().sorted(), ordered)
        XCTAssertLessThan(Self.ref(0x00FF, 1), Self.ref(0x0100, 0), "the block counts as a number, not as bytes")
        // Stored references are checked like received ones.
        XCTAssertEqual(try JSONDecoder().decode(PadRef.self, from: try JSONEncoder().encode(ref)), ref)
        XCTAssertThrowsError(try JSONDecoder().decode(PadRef.self, from: Data(#"{"block":1,"cell":2}"#.utf8)))
    }

    func testBlockKindIsFixedByTheIndex() {
        for index in [UInt16(0), 2, 4, 0x1000, 0xFFFE] { XCTAssertEqual(PadKind(block: index), .link) }
        for index in [UInt16(1), 3, 5, 0x1001, 0xFFFF] { XCTAssertEqual(PadKind(block: index), .text) }
        XCTAssertEqual(Self.ref(6, 1).kind, .link)
        XCTAssertEqual(Self.ref(7, 0).kind, .text)
        XCTAssertEqual(PadGeometry.blockLength, 2 * PadGeometry.halfLength)
        XCTAssertEqual(PadGeometry.halfLength, PadGeometry.cellsPerHalf * PadGeometry.cellLength)
        XCTAssertEqual(PadGeometry.cellLength, 3 * PadGeometry.keyLength)
        XCTAssertEqual(PadGeometry.cellLength, PadGeometry.keyLength + PadGeometry.streamLength)
        XCTAssertEqual(PadGeometry.blockLength, PadGeometry.chunkLength * PadGeometry.chunksPerBlock)
        XCTAssertEqual(PadGeometry.padTextLength, PadRef.encodedLength + PadGeometry.streamLength + Poly1305.tagLength)
    }

    // MARK: Blocks

    func testAnIndexIsNeverWrittenTwice() {
        var rng = SplitMix64(seed: 10)
        var book = PadBook(localIsLow: true, marker: Data())
        let first = Self.bytes(384, &rng), other = Self.bytes(384, &rng)
        XCTAssertFalse(book.holds(4))
        XCTAssertTrue(book.store(block: 4, bytes: first))
        XCTAssertTrue(book.holds(4))
        let before = book
        XCTAssertFalse(book.store(block: 4, bytes: other), "an index that exists is never rewritten")
        XCTAssertFalse(book.store(block: 4, bytes: first), "not even with the same bytes")
        XCTAssertFalse(book.store(block: 3, bytes: other), "nor is one below it filled in afterwards")
        XCTAssertFalse(book.store(block: 5, bytes: other.dropLast()), "383 bytes")
        XCTAssertFalse(book.store(block: 5, bytes: other + [0]), "385 bytes")
        XCTAssertFalse(book.store(block: 5, bytes: Data()), "nothing")
        XCTAssertFalse(book.store(block: 5, bytes: Data(count: 384)), "an all-zero block is no pad")
        XCTAssertFalse(book.store(block: 5, bytes: other, digest: Data(count: 7)), "a digest is 8 bytes")
        XCTAssertEqual(book, before, "a refused block changes nothing")
        XCTAssertEqual(Self.stored(book, block: 4), [UInt8](first))

        // Not even after the block was dropped: its index does not come round again.
        XCTAssertTrue(book.store(block: 5, bytes: other, digest: Data(repeating: 9, count: 8)))
        XCTAssertEqual(book.digest(of: 5), Data(repeating: 9, count: 8))
        XCTAssertNil(book.digest(of: 4))
        XCTAssertEqual(book.dropBlocks(below: 6), 2)
        XCTAssertFalse(book.holds(4))
        XCTAssertFalse(book.store(block: 4, bytes: first))
        XCTAssertFalse(book.store(block: 5, bytes: first))
        XCTAssertTrue(book.store(block: 6, bytes: first))
        // A slice with a non-zero start index is stored whole.
        XCTAssertTrue(book.store(block: 7, bytes: (Data([1, 2, 3]) + other).dropFirst(3)))
        XCTAssertEqual(Self.stored(book, block: 7), [UInt8](other))
    }

    func testNextRoundIsTheSmallestEvenNumberAboveEveryIndexHeld() {
        var rng = SplitMix64(seed: 11)
        func after(_ indices: [UInt16]) -> UInt16? {
            var book = PadBook(localIsLow: false, marker: Data())
            for index in indices { XCTAssertTrue(book.store(block: index, bytes: Self.bytes(384, &rng))) }
            return book.nextRound
        }
        XCTAssertEqual(after([]), 0)
        XCTAssertEqual(after([0]), 2)
        XCTAssertEqual(after([0, 1]), 2)
        XCTAssertEqual(after([0, 1, 2]), 4)
        XCTAssertEqual(after([7]), 8)
        XCTAssertEqual(after([8]), 10)
        XCTAssertEqual(after([0xFFFC]), 0xFFFE)
        XCTAssertEqual(after([0xFFFD]), 0xFFFE)
        XCTAssertNil(after([0xFFFE]), "the exchange ends at 0xFFFF")
        XCTAssertNil(after([0xFFFF]))

        // Dropping blocks does not bring their indices back.
        var book = PadBook(localIsLow: true, marker: Data())
        for index in [UInt16(0), 1, 2, 3] { XCTAssertTrue(book.store(block: index, bytes: Self.bytes(384, &rng))) }
        XCTAssertEqual(book.lowestIndex, 0)
        XCTAssertEqual(book.highestIndex, 3)
        XCTAssertEqual(book.dropBlocks(below: 2), 2)
        XCTAssertEqual(book.lowestIndex, 2)
        XCTAssertEqual(book.nextRound, 4)
        XCTAssertEqual(book.dropBlocks(below: 0xFFFF), 2)
        XCTAssertNil(book.lowestIndex)
        XCTAssertNil(book.highestIndex)
        XCTAssertEqual(book.nextRound, 4, "an emptied book still starts above what it once held")
        XCTAssertEqual(Self.decode(Self.encode(book)).nextRound, 4)
    }

    func testOnlySendUsableBlocksAreSentWith() throws {
        var rng = SplitMix64(seed: 12)
        let p = Parties(&rng)
        var books = Books(blocks: [0, 1, 2, 3], sendUsable: false, &rng)
        // Held, but the peer never confirmed them: nothing may be taken.
        XCTAssertEqual(books.low.counts, PadCounts(blocks: 4, sendUsableBlocks: 0, freshLinkCells: 0, freshTextCells: 0))
        XCTAssertNil(books.low.reserveLinkCell(for: .random()))
        XCTAssertThrowsError(try books.low.sealText("hi", channelID: p.channel, senderID: p.low, messageID: .random(), timestamp: 1)) {
            XCTAssertEqual($0 as? PadError, .noFreshTextCell)
        }
        XCTAssertFalse(books.low.canEstablish)
        // References INTO them are accepted all the same (§5.3).
        XCTAssertNotNil(books.low.peerLinkCell(Self.ref(0, 0)))

        XCTAssertFalse(books.low.markSendUsable(9), "a block that is not held")
        XCTAssertTrue(books.low.markSendUsable(2))
        XCTAssertTrue(books.low.markSendUsable(3))
        XCTAssertTrue(books.low.markSendUsable(3), "again is fine")
        XCTAssertEqual(books.low.counts, PadCounts(blocks: 4, sendUsableBlocks: 2, freshLinkCells: 2, freshTextCells: 2))
        XCTAssertEqual(books.low.reserveLinkCell(for: .random())?.ref, Self.ref(2, 0), "block 0 is not send-usable")
        let sealed = try books.low.sealText("hi", channelID: p.channel, senderID: p.low, messageID: .random(), timestamp: 1)
        XCTAssertEqual(PadRef(encoded: sealed.prefix(3)), Self.ref(3, 0), "block 1 is not send-usable")

        // A block whose digests differed is dead: never send-usable.
        XCTAssertTrue(books.low.markDead(1))
        XCTAssertFalse(books.low.markSendUsable(1))
        var reread = Self.decode(Self.encode(books.low))
        XCTAssertFalse(reread.markSendUsable(1), "and that is remembered")
        XCTAssertFalse(books.low.markDead(3), "a confirmed block stays confirmed")
        XCTAssertFalse(books.low.markDead(9))
        XCTAssertEqual(books.low.counts.sendUsableBlocks, 2)
    }

    func testDropBlocksBelowThePeersFloor() throws {
        var rng = SplitMix64(seed: 13)
        let p = Parties(&rng)
        var books = Books(blocks: [0, 1, 2, 3, 4], &rng)
        let offer = MessageID.random()
        XCTAssertEqual(books.low.reserveLinkCell(for: offer)?.ref, Self.ref(0, 0))
        XCTAssertEqual(books.low.dropBlocks(below: 0), 0)
        XCTAssertEqual(books.low.dropBlocks(below: 3), 3)
        XCTAssertEqual(books.low.dropBlocks(below: 3), 0)
        XCTAssertEqual([0, 1, 2, 3, 4].map { books.low.holds($0) }, [false, false, false, true, true])
        XCTAssertEqual(books.low.counts, PadCounts(blocks: 2, sendUsableBlocks: 2, freshLinkCells: 2, freshTextCells: 2))
        // The reserved cell went with its block: the offer that named it has to be dropped.
        XCTAssertNil(books.low.reservation)
        XCTAssertNil(books.low.reservedLinkCell(for: offer))
        // References into dropped blocks are refused; the rest still works.
        XCTAssertNil(books.low.peerLinkCell(Self.ref(2, 0)))
        XCTAssertNotNil(books.low.peerLinkCell(Self.ref(4, 0)))
        let old = try books.high.sealText("old", channelID: p.channel, senderID: p.high, messageID: .random(), timestamp: 5)
        XCTAssertEqual(PadRef(encoded: old.prefix(3)), Self.ref(1, 0))
        XCTAssertEqual(books.low.openText(old, channelID: p.channel, senderID: p.high, messageID: .random(), timestamp: 5), .failed)
        XCTAssertEqual(books.low.reserveLinkCell(for: .random())?.ref, Self.ref(4, 0))
    }

    // MARK: Our half: link cells

    func testLinkCellsAreTakenInOrderAndNeverAgain() {
        var rng = SplitMix64(seed: 20)
        var books = Books(blocks: [0, 1, 2, 3], &rng)
        XCTAssertEqual(books.low.counts.freshLinkCells, 4)
        var seen: [PadRef] = []
        for expected in [Self.ref(0, 0), Self.ref(0, 1), Self.ref(2, 0), Self.ref(2, 1)] {
            let offer = MessageID.random()
            let cell = books.low.reserveLinkCell(for: offer)
            XCTAssertEqual(cell?.ref, expected)
            // The bytes are the low half's cell: mask ‖ offer_key ‖ accept_key.
            let truth = books.cell(expected, ownerIsLow: true)
            XCTAssertEqual(cell?.mask, Data(truth[0..<32]))
            XCTAssertEqual(cell?.offerKey, Data(truth[32..<64]))
            XCTAssertEqual(cell?.acceptKey, Data(truth[64..<96]))
            seen.append(expected)
            // Abandoned or completed, the cell is spent either way and never comes back.
            XCTAssertTrue(books.low.spendReserved(offerID: offer))
            XCTAssertEqual(books.low.counts.freshLinkCells, 4 - seen.count)
        }
        XCTAssertNil(books.low.reserveLinkCell(for: .random()), "no link cell left")
        XCTAssertEqual(seen, seen.sorted())
        // The high phone takes its own half: other bytes, same references.
        let high = books.high.reserveLinkCell(for: .random())
        XCTAssertEqual(high?.ref, Self.ref(0, 0))
        XCTAssertEqual(high?.mask, Data(books.cell(Self.ref(0, 0), ownerIsLow: false)[0..<32]))
        XCTAssertNotEqual(high?.mask, Data(books.cell(Self.ref(0, 0), ownerIsLow: true)[0..<32]))
    }

    /// "Only above every link cell this phone has taken before": a fresh cell below the mark is
    /// never taken, even when it is the only one left.
    func testLinkCellsAreOnlyTakenAboveTheHighWaterMark() {
        var rng = SplitMix64(seed: 21)
        var books = Books(blocks: [0, 2, 4], sendUsable: false, &rng)
        XCTAssertTrue(books.low.markSendUsable(2))
        let first = MessageID.random()
        XCTAssertEqual(books.low.reserveLinkCell(for: first)?.ref, Self.ref(2, 0))
        XCTAssertTrue(books.low.spendReserved(offerID: first))
        // Block 0 becomes usable afterwards. Its cells are fresh, and below the mark.
        XCTAssertTrue(books.low.markSendUsable(0))
        XCTAssertEqual(books.low.counts.freshLinkCells, 1, "cells below the mark do not count")
        XCTAssertFalse(books.low.canEstablish)
        let second = MessageID.random()
        XCTAssertEqual(books.low.reserveLinkCell(for: second)?.ref, Self.ref(2, 1))
        XCTAssertTrue(books.low.spendReserved(offerID: second))
        XCTAssertNil(books.low.reserveLinkCell(for: .random()), "block 0's cells are never taken")
        XCTAssertEqual(books.low.counts.freshLinkCells, 0)

        // The mark outlives its block, a reload, and both together.
        books.low = Self.decode(Self.encode(books.low))
        XCTAssertNil(books.low.reserveLinkCell(for: .random()))
        XCTAssertEqual(books.low.dropBlocks(below: 3), 2)
        XCTAssertNil(books.low.reserveLinkCell(for: .random()))
        XCTAssertTrue(books.low.markSendUsable(4))
        books.low = Self.decode(Self.encode(books.low))
        XCTAssertEqual(books.low.reserveLinkCell(for: .random())?.ref, Self.ref(4, 0))
    }

    func testACellReservedForOneOfferIsNotHandedToAnother() {
        var rng = SplitMix64(seed: 22)
        var books = Books(blocks: [0, 2], &rng)
        let x = MessageID.random(), y = MessageID.random()
        XCTAssertNil(books.low.reservation)
        XCTAssertNil(books.low.reservedLinkCell(for: x))
        let cell = books.low.reserveLinkCell(for: x)
        XCTAssertEqual(cell?.ref, Self.ref(0, 0))
        XCTAssertEqual(books.low.reservation, PadReservation(offerID: x, ref: Self.ref(0, 0)))
        XCTAssertEqual(books.low.counts.freshLinkCells, 3, "a reserved cell is no longer there to take")

        // Another offer gets nothing while x holds the reservation: at most one at a time.
        let before = books.low
        XCTAssertNil(books.low.reserveLinkCell(for: y))
        XCTAssertNil(books.low.reservedLinkCell(for: y))
        XCTAssertFalse(books.low.spendReserved(offerID: y), "y holds nothing to spend")
        XCTAssertEqual(books.low, before)

        // The same offer gets the same cell, bytes intact, however often it asks (a re-sent
        // offer carries the same cell and tag), also after a reload.
        for _ in 0..<3 {
            let again = books.low.reserveLinkCell(for: x)
            XCTAssertEqual(again?.ref, cell?.ref)
            XCTAssertEqual(again?.mask, cell?.mask)
            XCTAssertEqual(again?.offerKey, cell?.offerKey)
            XCTAssertEqual(again?.acceptKey, cell?.acceptKey)
            XCTAssertEqual(books.low, before)
            books.low = Self.decode(Self.encode(books.low))
        }
        XCTAssertEqual(books.low.reservedLinkCell(for: x)?.acceptKey, cell?.acceptKey)

        // Spending ends it; once is enough, twice is harmless.
        XCTAssertTrue(books.low.spendReserved(offerID: x))
        XCTAssertFalse(books.low.spendReserved(offerID: x))
        XCTAssertNil(books.low.reservation)
        XCTAssertNil(books.low.reservedLinkCell(for: x))
        // The same offer ID asking again gets a NEW cell, never the spent one.
        XCTAssertEqual(books.low.reserveLinkCell(for: y)?.ref, Self.ref(0, 1))
        XCTAssertNil(books.low.reserveLinkCell(for: x))
    }

    func testCountsAndCanEstablish() throws {
        var rng = SplitMix64(seed: 23)
        let p = Parties(&rng)
        // One link block: two link cells, not enough.
        var one = Books(blocks: [0, 1], &rng)
        XCTAssertEqual(one.low.counts, PadCounts(blocks: 2, sendUsableBlocks: 2, freshLinkCells: 2, freshTextCells: 2))
        XCTAssertFalse(one.low.canEstablish)
        XCTAssertEqual(PadBook(localIsLow: true, marker: Data()).counts, PadCounts(), "an empty pad counts nothing")
        _ = try one.low.sealText("a", channelID: p.channel, senderID: p.low, messageID: .random(), timestamp: 1)
        XCTAssertEqual(one.low.counts.freshTextCells, 1)
        XCTAssertEqual(one.high.counts.freshTextCells, 2, "the other half is untouched")
        // Two link blocks: four, the three heavy ticks.
        var two = Books(blocks: [0, 1, 2], sendUsable: false, &rng)
        XCTAssertFalse(two.high.canEstablish, "held is not enough: they must be send-usable")
        XCTAssertTrue(two.high.markSendUsable(0))
        XCTAssertFalse(two.high.canEstablish)
        XCTAssertTrue(two.high.markSendUsable(2))
        XCTAssertTrue(two.high.canEstablish)
        XCTAssertEqual(two.high.counts, PadCounts(blocks: 3, sendUsableBlocks: 2, freshLinkCells: 4, freshTextCells: 0))
        // Receiving does not use up our own cells.
        XCTAssertTrue(two.high.spendPeerLinkCell(Self.ref(0, 0)))
        XCTAssertTrue(two.high.canEstablish)
        // Taking one does.
        XCTAssertNotNil(two.high.reserveLinkCell(for: .random()))
        XCTAssertFalse(two.high.canEstablish)
        XCTAssertEqual(two.high.counts.freshLinkCells, 3)
    }

    // MARK: The peer's half: link cells

    func testPeerLinkCellLookupChangesNothingAndRefusesWhatItMust() {
        var rng = SplitMix64(seed: 30)
        var books = Books(blocks: [0, 1, 2, 4], sendUsable: false, &rng)
        let before = books.high
        // The high phone looks up the LOW phone's cell.
        let cell = books.high.peerLinkCell(Self.ref(2, 0))
        let truth = books.cell(Self.ref(2, 0), ownerIsLow: true)
        XCTAssertEqual(cell?.ref, Self.ref(2, 0))
        XCTAssertEqual(cell?.mask, Data(truth[0..<32]))
        XCTAssertEqual(cell?.offerKey, Data(truth[32..<64]))
        XCTAssertEqual(cell?.acceptKey, Data(truth[64..<96]))
        XCTAssertNil(books.high.peerLinkCell(Self.ref(6, 0)), "a block that is not held")
        XCTAssertNil(books.high.peerLinkCell(Self.ref(1, 0)), "a text block has no link cells")
        XCTAssertNil(books.high.peerLinkCell(Self.ref(1, 1)))
        XCTAssertNil(books.high.peerLinkCell(Self.ref(3, 0)))
        XCTAssertEqual(books.high, before, "looking up changes nothing: forged references cannot burn pad")

        // Accept (2, 0): it is spent, and so is everything at or below it, fresh or not.
        XCTAssertTrue(books.high.spendPeerLinkCell(Self.ref(2, 0)))
        XCTAssertNil(books.high.peerLinkCell(Self.ref(2, 0)), "spent")
        XCTAssertNil(books.high.peerLinkCell(Self.ref(0, 0)), "an offer abandoned before the accepted one")
        XCTAssertNil(books.high.peerLinkCell(Self.ref(0, 1)))
        XCTAssertNotNil(books.high.peerLinkCell(Self.ref(2, 1)))
        XCTAssertNotNil(books.high.peerLinkCell(Self.ref(4, 0)))
        // Our own half is another matter: its order is ours.
        XCTAssertTrue(books.high.markSendUsable(0))
        XCTAssertEqual(books.high.reserveLinkCell(for: .random())?.ref, Self.ref(0, 0))

        // Spending again is harmless (the launch tidy-up does it), and never lowers the mark.
        let spent = books.high
        XCTAssertFalse(books.high.spendPeerLinkCell(Self.ref(2, 0)))
        XCTAssertFalse(books.high.spendPeerLinkCell(Self.ref(1, 0)), "not a link cell")
        XCTAssertEqual(books.high, spent)
        XCTAssertTrue(books.high.spendPeerLinkCell(Self.ref(0, 1)), "a lower cell is zeroed")
        XCTAssertNotNil(books.high.peerLinkCell(Self.ref(2, 1)), "and the mark stays where it was")
        XCTAssertNil(books.high.peerLinkCell(Self.ref(0, 1)))

        // The mark outlives a reload and the block.
        books.high = Self.decode(Self.encode(books.high))
        XCTAssertNil(books.high.peerLinkCell(Self.ref(0, 0)))
        XCTAssertTrue(books.high.spendPeerLinkCell(Self.ref(4, 1)))
        books.high.dropBlocks(below: 4)
        XCTAssertNil(books.high.peerLinkCell(Self.ref(4, 0)), "below the highest accepted, though fresh")
    }

    // MARK: Zero means zero

    func testSpentCellsAreZeroInTheBookAndInItsFile() throws {
        var rng = SplitMix64(seed: 40)
        let p = Parties(&rng)
        var books = Books(blocks: [0, 1], &rng)
        func secrets(_ ref: PadRef, ownerIsLow: Bool) -> [[UInt8]] {
            let cell = books.cell(ref, ownerIsLow: ownerIsLow)
            return [cell, Array(cell[0..<32]), Array(cell[32..<64]), Array(cell[64..<96]), Array(cell[32..<96])]
        }
        /// Cells spent so far, per book and block, as byte ranges of the block.
        var spent: [String: [Range<Int>]] = [:]
        func assertGone(_ ref: PadRef, ownerIsLow: Bool, from book: PadBook, line: UInt = #line) {
            for secret in secrets(ref, ownerIsLow: ownerIsLow) {
                XCTAssertFalse(Self.leaks(secret, in: book), "\(secret.count) bytes of a spent cell", line: line)
            }
            let start = (ownerIsLow ? 0 : 192) + Int(ref.cell) * 96
            spent["\(book.localIsLow) \(ref.block)", default: []].append(start ..< start + 96)
            // The spent cells are zero in the file, and every other byte of the block is as it was.
            var expected = [UInt8](books.truth[ref.block]!)
            for range in spent["\(book.localIsLow) \(ref.block)"]! {
                expected.replaceSubrange(range, with: [UInt8](repeating: 0, count: 96))
            }
            XCTAssertEqual(Self.stored(book, block: ref.block), expected, line: line)
        }
        // The detector works: fresh cells are in the file.
        for secret in secrets(Self.ref(0, 0), ownerIsLow: true) { XCTAssertTrue(Self.leaks(secret, in: books.low)) }
        for secret in secrets(Self.ref(1, 1), ownerIsLow: false) { XCTAssertTrue(Self.leaks(secret, in: books.low)) }

        // Our link cell: reserved keeps its bytes (the accept is still to be checked), spent zeroes them.
        let offer = MessageID.random()
        XCTAssertNotNil(books.low.reserveLinkCell(for: offer))
        XCTAssertTrue(Self.leaks(books.cell(Self.ref(0, 0), ownerIsLow: true), in: books.low))
        books.low.spendReserved(offerID: offer)
        assertGone(Self.ref(0, 0), ownerIsLow: true, from: books.low)

        // The peer's link cell.
        books.low.spendPeerLinkCell(Self.ref(0, 1))
        assertGone(Self.ref(0, 1), ownerIsLow: false, from: books.low)

        // Our text cell: zeroed by the time the sealed text exists.
        let id = MessageID.random()
        let sealed = try books.low.sealText("zero me", channelID: p.channel, senderID: p.low, messageID: id, timestamp: 9)
        assertGone(Self.ref(1, 0), ownerIsLow: true, from: books.low)

        // The peer's text cell: zeroed when the text opens.
        XCTAssertTrue(Self.leaks(books.cell(Self.ref(1, 0), ownerIsLow: true), in: books.high))
        XCTAssertEqual(books.high.openText(sealed, channelID: p.channel, senderID: p.low, messageID: id, timestamp: 9),
                       .opened("zero me"))
        assertGone(Self.ref(1, 0), ownerIsLow: true, from: books.high)

        // And the untouched cells are still whole.
        XCTAssertTrue(Self.leaks(books.cell(Self.ref(0, 1), ownerIsLow: true), in: books.low))
        XCTAssertTrue(Self.leaks(books.cell(Self.ref(1, 1), ownerIsLow: true), in: books.low))
    }

    /// The book and a link cell say nothing of their bytes when printed, interpolated or dumped.
    func testNothingSecretInPrint() {
        var rng = SplitMix64(seed: 41)
        var books = Books(blocks: [0, 1], &rng)
        let cell = books.low.reserveLinkCell(for: .random())!
        var printed = "\(books.low) \(String(describing: books.low)) \(String(reflecting: books.low)) "
        printed += "\(cell) \(String(reflecting: cell)) \(String(describing: Optional(cell))) \([cell]) "
        dump(books.low, to: &printed)
        dump(cell, to: &printed)
        dump([cell], to: &printed)
        XCTAssertTrue(printed.contains("link cells: 1"))
        XCTAssertTrue(printed.contains("PadLinkCell(0.0)"))

        // Pad bytes could show as hex, or as numbers (one per line in a dump, or in a list).
        let numbers = printed.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        func showsAsNumbers(_ window: [UInt8]) -> Bool {
            let wanted = window.map { Int($0) }
            guard numbers.count >= wanted.count else { return false }
            return (0 ... numbers.count - wanted.count).contains { Array(numbers[$0 ..< $0 + wanted.count]) == wanted }
        }
        XCTAssertTrue(showsAsNumbers([0, 0]), "the detector sees numbers: the reference 0.0 is printed")
        for index in [UInt16(0), 1] {
            let block = [UInt8](books.truth[index]!)
            for start in stride(from: 0, to: 384, by: 4) {
                let window = Array(block[start ..< start + 4])
                XCTAssertFalse(printed.lowercased().contains(Data(window).hex), "pad bytes in print, as hex")
                XCTAssertFalse(showsAsNumbers(window), "pad bytes in print, as numbers")
            }
        }
        XCTAssertFalse(printed.contains(Data(books.cell(Self.ref(0, 0), ownerIsLow: true)[0..<32]).base64EncodedString()))
    }

    func testBookSurvivesItsFileAndRefusesADamagedOne() throws {
        var rng = SplitMix64(seed: 42)
        let p = Parties(&rng)
        var books = Books(blocks: [0, 1, 2], &rng)
        _ = books.low.reserveLinkCell(for: .random())
        _ = try books.low.sealText("x", channelID: p.channel, senderID: p.low, messageID: .random(), timestamp: 1)
        books.low.spendPeerLinkCell(Self.ref(0, 1))
        let data = Self.encode(books.low)
        XCTAssertEqual(Self.decode(data), books.low)
        XCTAssertEqual(Self.decode(data).marker, Data("marker".utf8))
        XCTAssertTrue(Self.decode(data).localIsLow)

        // A file that cannot be what this code wrote is refused whole: unavailable, never "empty".
        func damaged(_ change: (inout [String: Any]) -> Void) -> Data {
            var object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            change(&object)
            return try! JSONSerialization.data(withJSONObject: object)
        }
        func blocks(_ object: [String: Any]) -> [[String: Any]] { object["blocks"] as! [[String: Any]] }
        let cases: [(String, Data)] = [
            ("a short block", damaged { var b = blocks($0); b[1]["bytes"] = Data(count: 383).base64EncodedString(); $0["blocks"] = b }),
            ("a long block", damaged { var b = blocks($0); b[1]["bytes"] = Data(count: 385).base64EncodedString(); $0["blocks"] = b }),
            ("blocks out of order", damaged { $0["blocks"] = Array(blocks($0).reversed()) }),
            ("an index twice", damaged { var b = blocks($0); b[1]["index"] = 0; $0["blocks"] = b }),
            ("a fifth cell", damaged { var b = blocks($0); b[0]["spent"] = 16; $0["blocks"] = b }),
            ("no high-water index", damaged { $0["highestStored"] = nil }),
            ("a high-water index below a block", damaged { $0["highestStored"] = 1 }),
            ("a reserved cell 2", damaged { var r = $0["reservation"] as! [String: Any]; r["ref"] = ["block": 0, "cell": 2]; $0["reservation"] = r }),
            ("a reservation above the mark", damaged { var r = $0["reservation"] as! [String: Any]; r["ref"] = ["block": 2, "cell": 0]; $0["reservation"] = r }),
            ("a reserved text cell", damaged { var r = $0["reservation"] as! [String: Any]; r["ref"] = ["block": 1, "cell": 0]; $0["reservation"] = r
                                                $0["linkTaken"] = ["block": 1, "cell": 0] }),
            ("no blocks at all", damaged { $0["blocks"] = nil }),
            ("a file version from the future", damaged { $0["version"] = 2 }),
            ("no file version", damaged { $0["version"] = nil }),
            ("no side", damaged { $0["localIsLow"] = nil }),
        ]
        XCTAssertNoThrow(try JSONDecoder().decode(PadBook.self, from: damaged { _ in }))
        for (what, file) in cases {
            XCTAssertThrowsError(try JSONDecoder().decode(PadBook.self, from: file), what)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(PadBook.self, from: Data()))

        // A spent mark is believed even where the file kept bytes: the cell comes back zero.
        let spentFirst = damaged { var b = blocks($0); b[2]["spent"] = 1; $0["blocks"] = b }
        let reread = try JSONDecoder().decode(PadBook.self, from: spentFirst)
        XCTAssertEqual(Array(Self.stored(reread, block: 2)![0..<96]), [UInt8](repeating: 0, count: 96))
        XCTAssertFalse(Self.leaks(books.cell(Self.ref(2, 0), ownerIsLow: true), in: reread))
    }

    // MARK: Pad text

    func testSealRefusesWhatItCannotSealWhole() throws {
        var rng = SplitMix64(seed: 50)
        let p = Parties(&rng)
        var books = Books(blocks: [0, 1, 3], &rng)
        func seal(_ text: String) throws -> Data {
            try books.low.sealText(text, channelID: p.channel, senderID: p.low, messageID: .random(), timestamp: 77)
        }
        let before = books.low
        XCTAssertThrowsError(try seal("")) { XCTAssertEqual($0 as? PadError, .emptyText) }
        XCTAssertThrowsError(try seal(String(repeating: "a", count: 64))) { XCTAssertEqual($0 as? PadError, .textTooLong) }
        XCTAssertThrowsError(try seal(String(repeating: "a", count: 1000))) { XCTAssertEqual($0 as? PadError, .textTooLong) }
        // 22 euro signs are 66 bytes; so are 16 padlocks and a letter over: never cut to fit.
        XCTAssertThrowsError(try seal(String(repeating: "€", count: 22))) { XCTAssertEqual($0 as? PadError, .textTooLong) }
        XCTAssertThrowsError(try seal(String(repeating: "🔒", count: 16))) { XCTAssertEqual($0 as? PadError, .textTooLong) }
        XCTAssertEqual(books.low, before, "a refused text takes no cell")

        // Lowest fresh text cell first, through every block; then there is none, and no fallback.
        let texts = [String(repeating: "a", count: 63), String(repeating: "€", count: 21), "k", "🔒 ok"]
        let expected = [Self.ref(1, 0), Self.ref(1, 1), Self.ref(3, 0), Self.ref(3, 1)]
        var seen = Set<Data>()
        for (text, ref) in zip(texts, expected) {
            let sealed = try seal(text)
            XCTAssertEqual(sealed.count, 83, "every pad text is 83 bytes, whatever the text's length")
            XCTAssertEqual(PadRef(encoded: sealed.prefix(3)), ref)
            XCTAssertTrue(seen.insert(sealed).inserted)
            // The ciphertext is plain XOR the cell's stream, and nothing of the text shows.
            let stream = books.cell(ref, ownerIsLow: true)[32...]
            let plain = zip(sealed.dropFirst(3).prefix(64), stream).map { $0 ^ $1 }
            XCTAssertEqual(plain, Self.plain([UInt8](text.utf8)))
        }
        XCTAssertEqual(books.low.counts.freshTextCells, 0)
        XCTAssertThrowsError(try seal("one more")) { XCTAssertEqual($0 as? PadError, .noFreshTextCell) }
        // Text never takes a link cell.
        XCTAssertEqual(books.low.counts.freshLinkCells, 2)
    }

    /// A text sealed by one book opens in the peer's book, once, and nowhere else. Every wrong
    /// input gives `.failed` and leaves the cell fresh.
    func testTextOpensInThePeerBookOnceAndNowhereElse() throws {
        var rng = SplitMix64(seed: 51)
        for trial in 0..<150 {
            let p = Parties(&rng)
            let senderIsLow = Bool.random(using: &rng)
            let base = UInt16.random(in: 0...500, using: &rng) * 2
            let books = Books(blocks: [base, base + 1, base + 2, base + 3], &rng)
            let other = Books(blocks: [base, base + 1, base + 2, base + 3], &rng)   // another pair's pad
            let length = Int.random(in: 1...63, using: &rng)
            let text = String((0..<length).map { _ in Character(UnicodeScalar(UInt8.random(in: 0x20...0x7E, using: &rng))) })
            let id = try MessageID(bytes: Self.bytes(8, &rng)), otherID = try MessageID(bytes: Self.bytes(8, &rng))
            let timestamp = UInt64.random(in: 0 ... .max - 1, using: &rng)
            let sender = p.id(low: senderIsLow), receiver = p.id(low: !senderIsLow)
            var (own, peer) = senderIsLow ? (books.low, books.high) : (books.high, books.low)

            // Sometimes the text uses the second cell, or the second text block.
            for _ in 0..<Int.random(in: 0...3, using: &rng) {
                _ = try own.sealText("earlier", channelID: p.channel, senderID: sender, messageID: .random(), timestamp: 1)
            }
            let sealed = try own.sealText(text, channelID: p.channel, senderID: sender, messageID: id, timestamp: timestamp)
            let ref = try XCTUnwrap(PadRef(encoded: sealed.prefix(3)))
            XCTAssertEqual(ref.kind, .text)

            let fresh = peer
            func refused(_ padText: Data, channel: ChannelID? = nil, from: IdentityID? = nil, id messageID: MessageID? = nil,
                         at time: UInt64? = nil, _ what: String, line: UInt = #line) {
                XCTAssertEqual(peer.openText(padText, channelID: channel ?? p.channel, senderID: from ?? sender,
                                             messageID: messageID ?? id, timestamp: time ?? timestamp),
                               .failed, "trial \(trial): \(what)", line: line)
                XCTAssertEqual(peer, fresh, "trial \(trial): \(what) changed the book", line: line)
            }
            refused(sealed, channel: ChannelID.random(), "wrong channel")
            refused(sealed, from: receiver, "wrong sender (our own ID)")
            refused(sealed, from: try IdentityID(bytes: Self.bytes(16, &rng)), "wrong sender")
            refused(sealed, id: otherID, "wrong message ID")
            refused(sealed, at: timestamp + 1, "wrong timestamp")
            refused(sealed, at: timestamp ^ (1 << UInt64.random(in: 0..<64, using: &rng)), "wrong timestamp")
            // Any one bit of the ciphertext or the tag.
            for _ in 0..<12 {
                var bent = sealed
                let bit = Int.random(in: 24 ..< 83 * 8, using: &rng)
                bent[bit / 8] ^= 1 << UInt8(bit % 8)
                refused(bent, "bit \(bit) flipped")
            }
            // Any other reference: the other cell, another text block, a cell that does not
            // exist, a block that is not held, and a link block.
            for wrong in [Data([UInt8(ref.block >> 8), UInt8(ref.block & 0xff), ref.cell ^ 1]),
                          Self.ref(ref.block == base + 1 ? base + 3 : base + 1, ref.cell).encoded,
                          Data([UInt8(ref.block >> 8), UInt8(ref.block & 0xff), 2]),
                          Data([UInt8(ref.block >> 8), UInt8(ref.block & 0xff), 0x80 | ref.cell]),
                          Self.ref(base + 5, ref.cell).encoded, Self.ref(base, ref.cell).encoded,
                          Self.ref(base + 2, ref.cell).encoded] {
                refused(wrong + sealed.dropFirst(3), "reference \(wrong.hex)")
            }
            // Wrong length: refused before any work.
            refused(sealed.dropLast(), "82 bytes")
            refused(sealed + [0], "84 bytes")
            refused(Data(), "nothing")

            // Nowhere else: not in the sender's own book (its half there is the receiver's),
            // not in another pair's.
            var reflected = own
            XCTAssertEqual(reflected.openText(sealed, channelID: p.channel, senderID: sender, messageID: id,
                                              timestamp: timestamp), .failed)
            XCTAssertEqual(reflected, own)
            var stranger = senderIsLow ? other.high : other.low
            XCTAssertEqual(stranger.openText(sealed, channelID: p.channel, senderID: sender, messageID: id,
                                             timestamp: timestamp), .failed)

            // The real one: opened, then a duplicate for ever, also after a reload.
            XCTAssertEqual(peer.openText(sealed, channelID: p.channel, senderID: sender, messageID: id, timestamp: timestamp),
                           .opened(text), "trial \(trial)")
            XCTAssertNotEqual(peer, fresh)
            XCTAssertEqual(peer.openText(sealed, channelID: p.channel, senderID: sender, messageID: id, timestamp: timestamp),
                           .duplicate)
            peer = Self.decode(Self.encode(peer))
            XCTAssertEqual(peer.openText(sealed, channelID: p.channel, senderID: sender, messageID: id, timestamp: timestamp),
                           .duplicate)
            // Anything at all that names the spent cell is a duplicate: nothing is computed for it.
            var bent = sealed
            bent[40] ^= 1
            XCTAssertEqual(peer.openText(bent, channelID: p.channel, senderID: sender, messageID: otherID, timestamp: 0),
                           .duplicate)
        }
    }

    /// The block kind is the index's, not the message's: a reference into a link block is
    /// refused as text even when its tag is right for the bytes that sit there, and a link
    /// lookup into a text block finds nothing.
    func testAReferenceOfTheWrongKindIsRefused() throws {
        var rng = SplitMix64(seed: 52)
        let p = Parties(&rng)
        var books = Books(blocks: [0, 1], &rng)
        let id = MessageID.random()
        // The low phone (or whoever holds its half) seals a text with LINK cell (0, 0), as if
        // it were a text cell: mask as MAC key, the two keys as stream.
        let linkRef = Self.ref(0, 0)
        let misused = Self.craft(ref: linkRef, cell: books.cell(linkRef, ownerIsLow: true), plain: Self.plain([UInt8]("hi".utf8)),
                                 p: p, senderIsLow: true, messageID: id, timestamp: 4)
        let before = books.high
        XCTAssertEqual(books.high.openText(misused, channelID: p.channel, senderID: p.low, messageID: id, timestamp: 4), .failed)
        XCTAssertEqual(books.high, before)
        XCTAssertNotNil(books.high.peerLinkCell(linkRef), "the link cell is still fresh")

        // The same bytes under a text reference open: the craft is sound, only the kind was wrong.
        let textRef = Self.ref(1, 0)
        let proper = Self.craft(ref: textRef, cell: books.cell(textRef, ownerIsLow: true), plain: Self.plain([UInt8]("hi".utf8)),
                                p: p, senderIsLow: true, messageID: id, timestamp: 4)
        XCTAssertEqual(books.high.openText(proper, channelID: p.channel, senderID: p.low, messageID: id, timestamp: 4),
                       .opened("hi"))

        // And a link lookup into a text block finds nothing, fresh as its cells are.
        XCTAssertNil(books.high.peerLinkCell(Self.ref(1, 1)))
        XCTAssertFalse(books.high.spendPeerLinkCell(Self.ref(1, 1)))
        var low = books.low
        XCTAssertEqual(low.openText(Self.craft(ref: Self.ref(1, 1), cell: books.cell(Self.ref(1, 1), ownerIsLow: false),
                                               plain: Self.plain([1]), p: p, senderIsLow: false, messageID: id, timestamp: 4),
                                    channelID: p.channel, senderID: p.high, messageID: id, timestamp: 4), .opened("\u{1}"))
    }

    /// §6.2: a cell is spent on MAC success even if a later check fails. The tag is right, so
    /// the peer sealed it; it must not be openable a second time, and it is never shown.
    func testAnAuthenticButMalformedTextSpendsItsCell() throws {
        var rng = SplitMix64(seed: 53)
        let p = Parties(&rng)
        var zeroLength = [UInt8](repeating: 0, count: 64)
        zeroLength[5] = 0x41
        let malformed: [(String, [UInt8])] = [
            ("length 0", [UInt8](repeating: 0, count: 64)),
            ("length 0 with bytes after it", zeroLength),
            ("length 64", [64] + [UInt8](repeating: 0x41, count: 63)),
            ("length 255", [255] + [UInt8](repeating: 0x41, count: 63)),
            ("padding not zero", [2, 0x41, 0x42, 0x00, 0x01] + [UInt8](repeating: 0, count: 59)),
            ("last padding byte not zero", [2, 0x41, 0x42] + [UInt8](repeating: 0, count: 60) + [0x80]),
            ("a stray continuation byte", Self.plain([0x41, 0x80])),
            ("a byte that is never UTF-8", Self.plain([0xFF])),
            ("an overlong encoding", Self.plain([0xC0, 0x80])),
            ("a surrogate", Self.plain([0xED, 0xA0, 0x80])),
            ("a character cut short", Self.plain([0x41, 0xE2, 0x82])),
            ("a code point above U+10FFFF", Self.plain([0xF4, 0x90, 0x80, 0x80])),
            ("a 63-byte text ending mid-character", Self.plain([UInt8](repeating: 0x41, count: 62) + [0xC3])),
        ]
        for (what, plain) in malformed {
            var books = Books(blocks: [1], &rng)
            let ref = Self.ref(1, 0), id = MessageID.random()
            let forged = Self.craft(ref: ref, cell: books.cell(ref, ownerIsLow: false), plain: plain, p: p, senderIsLow: false,
                                    messageID: id, timestamp: 8)
            XCTAssertEqual(books.low.openText(forged, channelID: p.channel, senderID: p.high, messageID: id, timestamp: 8),
                           .failed, what)
            XCTAssertEqual(books.low.openText(forged, channelID: p.channel, senderID: p.high, messageID: id, timestamp: 8),
                           .duplicate, "\(what): the cell is spent")
            XCTAssertFalse(Self.leaks(books.cell(ref, ownerIsLow: false), in: books.low), what)
            // The other cell of the half is untouched and still opens a proper text.
            let good = Self.craft(ref: Self.ref(1, 1), cell: books.cell(Self.ref(1, 1), ownerIsLow: false),
                                  plain: Self.plain([UInt8]("fine".utf8)), p: p, senderIsLow: false, messageID: id, timestamp: 8)
            XCTAssertEqual(books.low.openText(good, channelID: p.channel, senderID: p.high, messageID: id, timestamp: 8),
                           .opened("fine"))
        }
        // The longest and the shortest proper texts do open; so does one that contains the
        // replacement character itself, and one with a zero byte in it (the length says where
        // the text ends, not a terminator).
        var books = Books(blocks: [1, 3], &rng)
        for (block, cell, text) in [(UInt16(1), UInt8(0), [UInt8](repeating: 0x7A, count: 63)), (1, 1, [0x7A]),
                                    (3, 0, [0x41, 0xEF, 0xBF, 0xBD, 0x42]), (3, 1, [0x41, 0x00, 0x42])] {
            let ref = Self.ref(block, cell), id = MessageID.random()
            let sealed = Self.craft(ref: ref, cell: books.cell(ref, ownerIsLow: false), plain: Self.plain(text), p: p,
                                    senderIsLow: false, messageID: id, timestamp: 8)
            XCTAssertEqual(books.low.openText(sealed, channelID: p.channel, senderID: p.high, messageID: id, timestamp: 8),
                           .opened(String(decoding: text, as: UTF8.self)))
        }
    }

    /// A cell that reads all zero is never used, spent mark or not: a zero stream would send
    /// the text itself, and a zero key authenticates anything.
    func testAnAllZeroCellIsNeverUsed() throws {
        var rng = SplitMix64(seed: 54)
        let p = Parties(&rng)
        var bytes = [UInt8](Self.bytes(384, &rng))
        bytes.replaceSubrange(0..<96, with: [UInt8](repeating: 0, count: 96))       // low cell 0
        bytes.replaceSubrange(192..<288, with: [UInt8](repeating: 0, count: 96))    // high cell 0
        for index in [UInt16(0), 1] {
            var low = PadBook(localIsLow: true, marker: Data()), high = PadBook(localIsLow: false, marker: Data())
            XCTAssertTrue(low.store(block: index, bytes: Data(bytes)) && low.markSendUsable(index))
            XCTAssertTrue(high.store(block: index, bytes: Data(bytes)) && high.markSendUsable(index))
            if index == 0 {
                XCTAssertEqual(low.counts.freshLinkCells, 1)
                XCTAssertEqual(low.reserveLinkCell(for: .random())?.ref, Self.ref(0, 1))
                XCTAssertNil(high.peerLinkCell(Self.ref(0, 0)))
                XCTAssertNotNil(low.peerLinkCell(Self.ref(0, 1)))
            } else {
                XCTAssertEqual(low.counts.freshTextCells, 1)
                let id = MessageID.random()
                let sealed = try low.sealText("x", channelID: p.channel, senderID: p.low, messageID: id, timestamp: 1)
                XCTAssertEqual(PadRef(encoded: sealed.prefix(3)), Self.ref(1, 1))
                // The tag a zero key gives (zero) over a "ciphertext" that is the plain text.
                let ct = Data(Self.plain([0x41]))
                let forged = Self.ref(1, 0).encoded + ct + Data(count: 16)
                XCTAssertEqual(high.openText(forged, channelID: p.channel, senderID: p.low, messageID: id, timestamp: 1), .failed)
            }
        }
    }

    // MARK: The blocker of the design review (it-soundness F1)

    /// Draft 1 let a reference choose the role of pad bytes. An adversary who withheld a pad
    /// text and knew its plaintext then knew its keystream, and could present those bytes as a
    /// MAC key (forging a text) or as a link cell (forging a restart). Here the same adversary
    /// tries every reference a receiver could accept, with every window of the keystream it
    /// knows as key material, and forges nothing; the withheld text still opens afterwards.
    func testKnownKeystreamNeverBecomesAKey() throws {
        var rng = SplitMix64(seed: 60)
        for trial in 0..<8 {
            let p = Parties(&rng)
            let books = Books(blocks: [0, 1, 2, 3], &rng)
            let senderIsLow = trial % 2 == 0
            var (sender, receiver) = senderIsLow ? (books.low, books.high) : (books.high, books.low)
            let senderID = p.id(low: senderIsLow)

            // The withheld text. The adversary knows the plaintext, so the 64 stream bytes.
            let text = "Come at once. Gate 4, 23:00. Bring the papers. Tell no one. \(trial)"
            let id = MessageID.random()
            let withheld = try sender.sealText(text, channelID: p.channel, senderID: senderID, messageID: id, timestamp: 1000)
            let usedRef = try XCTUnwrap(PadRef(encoded: withheld.prefix(3)))
            let known = zip(withheld.dropFirst(3).prefix(64), Self.plain([UInt8](text.utf8))).map { $0 ^ $1 }
            XCTAssertEqual(known, Array(books.cell(usedRef, ownerIsLow: senderIsLow)[32...]), "the adversary's keystream is right")

            let untouched = receiver
            // Every reference: all cells of every block held and of some that are not, in both
            // encodings the receiver might see, cell numbers that do not exist included.
            var references: [Data] = []
            for block in [UInt16(0), 1, 2, 3, 4, 5, 0x0100, 0x0101, 0xFFFE, 0xFFFF] {
                for cell in [UInt8(0), 1, 2, 3, 32, 0x80, 0xFF] { references.append(Data([UInt8(block >> 8), UInt8(block & 0xff), cell])) }
            }
            // Every 32-byte window of the known keystream as a would-be key.
            let windows = (0...32).map { Array(known[$0 ..< $0 + 32]) }
            let forgedText = Self.plain([UInt8]("Come alone. Gate 4, 23:00.".utf8))
            var textAttempts = 0, linkAttempts = 0

            for reference in references {
                // Trace A, text to text: a pad text whose MAC key is known keystream. The best
                // the adversary can do for the ciphertext is to use more known keystream.
                for (offset, key) in windows.enumerated() {
                    for ct in [Data(zip(forgedText, known).map { $0 ^ $1 }), Data(forgedText), Data(withheld.dropFirst(3).prefix(64))] {
                        for (channel, from) in [(p.channel, senderID), (p.channel, p.id(low: !senderIsLow))] {
                            guard let ref = PadRef(encoded: reference) else {
                                // Not a reference at all: refused outright.
                                XCTAssertEqual(receiver.openText(reference + ct + Data(count: 16), channelID: channel, senderID: from,
                                                                 messageID: id, timestamp: 1000), .failed)
                                continue
                            }
                            let input = PadMAC.textInput(channelID: channel, senderID: from, messageID: id, padRef: ref,
                                                         timestamp: 1000, ciphertext: ct)!
                            let forged = reference + ct + Poly1305.tag(key: Data(key), message: input)
                            XCTAssertEqual(receiver.openText(forged, channelID: channel, senderID: from, messageID: id, timestamp: 1000),
                                           .failed, "trial \(trial): forged text accepted at \(reference.hex), window \(offset)")
                            textAttempts += 1
                        }
                    }
                }
                // Traces B and C, text to restart offer: a link cell whose keys are known keystream.
                guard let ref = PadRef(encoded: reference) else { continue }
                guard let cell = receiver.peerLinkCell(ref) else { continue }
                XCTAssertEqual(ref.kind, .link, "only a link block has link cells")
                XCTAssertNotEqual(ref.block, usedRef.block, "never the block the text came from")
                let message = Self.bytes(1679, &rng)
                for key in windows {
                    XCTAssertNotEqual(cell.mask, Data(key))
                    XCTAssertNotEqual(cell.offerKey, Data(key))
                    XCTAssertNotEqual(cell.acceptKey, Data(key))
                    XCTAssertFalse(Poly1305.verify(tag: Poly1305.tag(key: Data(key), message: message), key: cell.offerKey,
                                                   message: message), "trial \(trial): forged offer tag at \(ref)")
                    linkAttempts += 1
                }
            }
            XCTAssertGreaterThan(textAttempts, 3000)
            XCTAssertGreaterThan(linkAttempts, 100)
            XCTAssertEqual(receiver, untouched, "none of it changed the receiver's pad")

            // Position by position: the bytes the adversary knows are stream bytes of a text
            // cell, and no key the receiver would ever use overlaps them.
            let start = (senderIsLow ? 0 : 192) + Int(usedRef.cell) * 96 + 32
            let knownRange = start ..< start + 64
            for cell in 0..<4 {
                let macKey = cell * 96 ..< cell * 96 + 32
                XCTAssertFalse(macKey.overlaps(knownRange), "a text MAC key over known keystream")
            }
            XCTAssertEqual(PadKind(block: usedRef.block), .text)

            // The genuine text, delivered at last, opens: nothing burned its cell.
            XCTAssertEqual(receiver.openText(withheld, channelID: p.channel, senderID: senderID, messageID: id, timestamp: 1000),
                           .opened(text))
        }
    }

    // MARK: No pad byte twice, whatever crashes

    /// One phone in the model: the book in memory and the last copy that reached the disk.
    private struct Phone {
        let isLow: Bool
        var book: PadBook
        var disk: Data
        /// Blocks this phone was told are send-usable (the peer's copy was on disk at the time).
        var confirmed = Set<UInt16>()
        var lastOfferRef: PadRef?
        var lastAcceptedRef: PadRef?

        init(isLow: Bool) {
            self.isLow = isLow
            book = PadBook(localIsLow: isLow, marker: Data([1, 2, 3]))
            disk = PadTests.encode(book)
        }

        /// A write that may fail. Only after `true` may anything derived from the book leave.
        mutating func write(_ succeeds: Bool) -> Bool {
            if succeeds { disk = PadTests.encode(book) }
            return succeeds
        }

        /// A crash: memory is gone, the last written copy is what there is.
        mutating func crash() { book = PadTests.decode(disk) }

        var diskBook: PadBook { PadTests.decode(disk) }
    }

    private struct Use: Hashable {
        let block: UInt16
        /// Position of the cell in the block: 0, 1 the low half, 2, 3 the high half.
        let slot: Int
    }

    private struct SentOffer { let from: Bool; let offerID: MessageID; let ref: PadRef; let tag: Data }
    private struct SentText { let from: Bool; let padText: Data; let messageID: MessageID; let timestamp: UInt64; let text: String }

    /// Random sequences of everything a pad book does, on both phones of a pair, with failed
    /// writes and crashes thrown in. A failed write means nothing was sent; a crash means the
    /// phone carries on from the last copy that was written. Whatever happens:
    ///
    ///   - no link cell authenticates offers with two different IDs, and none is accepted twice;
    ///   - no text cell seals two texts, and no text is shown twice;
    ///   - the bytes that leave are those of the cell the reference names, in the role its
    ///     position gives it (link cells in even blocks, text cells in odd ones, each phone
    ///     sending only with its own half, and only with blocks the peer confirmed);
    ///   - link cells go out, and are accepted, in strictly increasing order.
    func testNoPadByteLeavesThePhoneTwiceAcrossCrashesAndFailedWrites() throws {
        var totals = (offers: 0, accepts: 0, texts: 0, shown: 0, crashes: 0, failedWrites: 0, resent: 0, drops: 0)
        for seed in 0..<120 {
            var rng = SplitMix64(seed: 0xC0FFEE &+ UInt64(seed))
            let p = Parties(&rng)
            var phones = [Phone(isLow: true), Phone(isLow: false)]
            var truth: [UInt16: Data] = [:]
            let offerIDs = try (0..<5).map { _ in try MessageID(bytes: Self.bytes(8, &rng)) }
            var offerUse: [Use: MessageID] = [:], acceptUse = Set<Use>(), textUse: [Use: Data] = [:], shown = Set<Use>()
            var offers: [SentOffer] = [], texts: [SentText] = []
            let writeOK = { (rng: inout SplitMix64) in Int.random(in: 0..<100, using: &rng) < 80 }
            func context(_ what: String) -> String { "seed \(seed): \(what)" }
            func slot(_ ref: PadRef, ownerIsLow: Bool) -> Use { Use(block: ref.block, slot: (ownerIsLow ? 0 : 2) + Int(ref.cell)) }
            func trueCell(_ use: Use) -> [UInt8] {
                Array([UInt8](truth[use.block]!)[use.slot * 96 ..< use.slot * 96 + 96])
            }
            func offerMessage(_ id: MessageID, _ ref: PadRef) -> Data { Data("offer".utf8) + id.bytes + ref.encoded }

            for _ in 0..<260 {
                let who = Int.random(in: 0...1, using: &rng), other = 1 - who
                switch Int.random(in: 0..<100, using: &rng) {
                case 0..<8:
                    // A pad exchange: both start above everything either has held, and store
                    // the same new blocks. Either write may fail; a block is confirmed to a
                    // phone only once the other's copy is on disk.
                    guard let a = phones[0].book.nextRound, let b = phones[1].book.nextRound else { break }
                    var round = max(a, b)
                    for _ in 0..<Int.random(in: 1...4, using: &rng) {
                        let bytes = Self.bytes(384, &rng)
                        truth[round] = bytes
                        for i in 0...1 where Int.random(in: 0..<10, using: &rng) < 9 {
                            XCTAssertTrue(phones[i].book.store(block: round, bytes: bytes), context("store \(round)"))
                            if !phones[i].write(writeOK(&rng)) { totals.failedWrites += 1 }
                        }
                        for i in 0...1 where phones[1 - i].diskBook.holds(round) && Int.random(in: 0..<10, using: &rng) < 8 {
                            if phones[i].book.markSendUsable(round) {
                                phones[i].confirmed.insert(round)
                                _ = phones[i].write(writeOK(&rng))
                            }
                        }
                        // An index that is held is never written again.
                        for i in 0...1 where phones[i].book.holds(round) {
                            XCTAssertFalse(phones[i].book.store(block: round, bytes: Self.bytes(384, &rng)), context("rewrote \(round)"))
                        }
                        round += 1
                    }
                case 8..<30:
                    // Make (or re-send) an offer with a link cell.
                    let id = offerIDs.randomElement(using: &rng)!
                    guard let cell = phones[who].book.reserveLinkCell(for: id) else { break }
                    guard phones[who].write(writeOK(&rng)) else { totals.failedWrites += 1; break }
                    // It leaves the phone.
                    let use = slot(cell.ref, ownerIsLow: phones[who].isLow)
                    XCTAssertEqual(cell.ref.kind, .link, context("offer with a text cell"))
                    XCTAssertTrue(phones[who].confirmed.contains(cell.ref.block), context("offer with an unconfirmed block"))
                    let bytes = trueCell(use)
                    XCTAssertEqual([UInt8](cell.mask + cell.offerKey + cell.acceptKey), bytes, context("wrong bytes for \(cell.ref)"))
                    if let earlier = offerUse[use] {
                        XCTAssertEqual(earlier, id, context("link cell \(cell.ref) used for two offers"))
                        totals.resent += 1
                    } else {
                        if let last = phones[who].lastOfferRef {
                            XCTAssertGreaterThan(cell.ref, last, context("link cells out of order"))
                        }
                        phones[who].lastOfferRef = cell.ref
                        offerUse[use] = id
                        totals.offers += 1
                    }
                    offers.append(SentOffer(from: phones[who].isLow, offerID: id, ref: cell.ref,
                                            tag: Poly1305.tag(key: cell.offerKey, message: offerMessage(id, cell.ref))))
                case 30..<40:
                    // The offer is over (accepted or dropped): its cell is spent.
                    guard let held = phones[who].book.reservation else { break }
                    XCTAssertTrue(phones[who].book.spendReserved(offerID: held.offerID))
                    if !phones[who].write(writeOK(&rng)) { totals.failedWrites += 1 }
                case 40..<58:
                    // Receive an offer the other phone sent at any time (replays included).
                    guard let offer = offers.filter({ $0.from == phones[other].isLow }).randomElement(using: &rng) else { break }
                    guard let cell = phones[who].book.peerLinkCell(offer.ref),
                          Poly1305.verify(tag: offer.tag, key: cell.offerKey, message: offerMessage(offer.offerID, offer.ref)) else { break }
                    phones[who].book.spendPeerLinkCell(offer.ref)
                    guard phones[who].write(writeOK(&rng)) else { totals.failedWrites += 1; break }
                    // The accept leaves the phone: a tag under accept_key, and the mask is used.
                    let use = slot(offer.ref, ownerIsLow: !phones[who].isLow)
                    XCTAssertEqual([UInt8](cell.mask + cell.offerKey + cell.acceptKey), trueCell(use), context("wrong peer bytes"))
                    XCTAssertTrue(acceptUse.insert(use).inserted, context("link cell \(offer.ref) accepted twice"))
                    if let last = phones[who].lastAcceptedRef {
                        XCTAssertGreaterThan(offer.ref, last, context("accepted at or below an earlier link cell"))
                    }
                    phones[who].lastAcceptedRef = offer.ref
                    totals.accepts += 1
                case 58..<74:
                    // Seal and send a text.
                    let text = "t\(Int.random(in: 0..<1_000_000, using: &rng))"
                    let id = try MessageID(bytes: Self.bytes(8, &rng)), timestamp = UInt64.random(in: 1...1_000_000, using: &rng)
                    guard let padText = try? phones[who].book.sealText(text, channelID: p.channel, senderID: p.id(low: phones[who].isLow),
                                                                       messageID: id, timestamp: timestamp) else { break }
                    guard phones[who].write(writeOK(&rng)) else { totals.failedWrites += 1; break }
                    let ref = try XCTUnwrap(PadRef(encoded: padText.prefix(3)))
                    let use = slot(ref, ownerIsLow: phones[who].isLow)
                    XCTAssertEqual(ref.kind, .text, context("text with a link cell"))
                    XCTAssertTrue(phones[who].confirmed.contains(ref.block), context("text with an unconfirmed block"))
                    XCTAssertNil(textUse[use], context("text cell \(ref) sealed two texts"))
                    textUse[use] = padText
                    // Sealed with exactly that cell's bytes, in their roles.
                    let cell = trueCell(use)
                    XCTAssertEqual(padText, Self.craft(ref: ref, cell: cell, plain: Self.plain([UInt8](text.utf8)), p: p,
                                                       senderIsLow: phones[who].isLow, messageID: id, timestamp: timestamp),
                                   context("sealed with other bytes"))
                    texts.append(SentText(from: phones[who].isLow, padText: padText, messageID: id, timestamp: timestamp, text: text))
                    totals.texts += 1
                case 74..<88:
                    // Receive a text the other phone sent at any time (replays included),
                    // sometimes damaged.
                    guard let sent = texts.filter({ $0.from == phones[other].isLow }).randomElement(using: &rng) else { break }
                    var padText = sent.padText
                    let damaged = Int.random(in: 0..<4, using: &rng) == 0
                    if damaged { padText[Int.random(in: 3..<83, using: &rng)] ^= 0x10 }
                    let before = phones[who].book
                    let result = phones[who].book.openText(padText, channelID: p.channel, senderID: p.id(low: sent.from),
                                                           messageID: sent.messageID, timestamp: sent.timestamp)
                    if damaged { XCTAssertNotEqual(result, .opened(sent.text), context("a damaged text opened")) }
                    guard case .opened(let text) = result else {
                        XCTAssertEqual(phones[who].book, before, context("a text that did not open changed the book"))
                        break
                    }
                    XCTAssertEqual(text, sent.text)
                    // Written first, shown second: a failed write shows nothing.
                    guard phones[who].write(writeOK(&rng)) else { totals.failedWrites += 1; break }
                    let ref = try XCTUnwrap(PadRef(encoded: padText.prefix(3)))
                    XCTAssertTrue(shown.insert(slot(ref, ownerIsLow: sent.from)).inserted, context("text \(ref) shown twice"))
                    totals.shown += 1
                case 88..<92:
                    // The peer's floor moved: drop blocks below it.
                    guard let low = phones[who].book.lowestIndex, let high = phones[who].book.highestIndex else { break }
                    phones[who].book.dropBlocks(below: UInt16.random(in: low...high, using: &rng))
                    _ = phones[who].write(writeOK(&rng))
                    totals.drops += 1
                case 92..<97:
                    // Crash, and the launch tidy-up: a reservation the session no longer knows
                    // of is spent.
                    phones[who].crash()
                    totals.crashes += 1
                    if Bool.random(using: &rng), let held = phones[who].book.reservation {
                        phones[who].book.spendReserved(offerID: held.offerID)
                        _ = phones[who].write(writeOK(&rng))
                    }
                default:
                    _ = phones[who].write(true)
                }
            }
        }
        // The model did what it was meant to: every kind of event happened, many times.
        XCTAssertGreaterThan(totals.offers, 300, "\(totals)")
        XCTAssertGreaterThan(totals.accepts, 150, "\(totals)")
        XCTAssertGreaterThan(totals.texts, 300, "\(totals)")
        XCTAssertGreaterThan(totals.shown, 150, "\(totals)")
        XCTAssertGreaterThan(totals.crashes, 300, "\(totals)")
        XCTAssertGreaterThan(totals.failedWrites, 300, "\(totals)")
        XCTAssertGreaterThan(totals.resent, 100, "\(totals)")
        XCTAssertGreaterThan(totals.drops, 100, "\(totals)")
    }

    // MARK: MAC inputs

    func testMACInputsAreExactAndRefuseWrongLengths() throws {
        var rng = SplitMix64(seed: 70)
        let p = Parties(&rng)
        let offerID = try MessageID(bytes: Self.bytes(8, &rng))
        let kem = Self.bytes(1568, &rng), dh = Self.bytes(32, &rng), ref = Self.ref(0x0102, 1)

        let offer = try XCTUnwrap(PadMAC.offerInput(channelID: p.channel, initiatorID: p.high, responderID: p.low, offerID: offerID,
                                                    baseEpoch: 0x0304, kemPublicKey: kem, dhPublicKey: dh, padRef: ref))
        var expected = Data("NXTPTT/2 pad-offer".utf8) + p.channel.bytes + p.high.bytes + p.low.bytes + offerID.bytes
        expected += Data([3, 4]) + kem + dh + Data([1, 2, 1])
        XCTAssertEqual(offer, expected)
        XCTAssertEqual(offer.count, 1679)

        let accept = try XCTUnwrap(PadMAC.acceptInput(channelID: p.channel, initiatorID: p.high, responderID: p.low, offerID: offerID,
                                                      baseEpoch: 0x0304, kemCiphertext: kem, dhPublicKey: dh, padRef: ref))
        XCTAssertEqual(accept, Data("NXTPTT/2 pad-accept".utf8) + expected.dropFirst(18))
        XCTAssertEqual(accept.count, 1680)

        let ct = Self.bytes(64, &rng)
        let text = try XCTUnwrap(PadMAC.textInput(channelID: p.channel, senderID: p.low, messageID: offerID, padRef: ref,
                                                  timestamp: 0x0102030405060708, ciphertext: ct))
        var expectedText = Data("NXTPTT/2 pad-text".utf8) + p.channel.bytes + p.low.bytes + offerID.bytes + Data([1, 2, 1])
        expectedText += Data([1, 2, 3, 4, 5, 6, 7, 8]) + ct
        XCTAssertEqual(text, expectedText)
        XCTAssertEqual(text.count, 132)

        // The roles of the two identities are part of the input.
        XCTAssertNotEqual(offer, PadMAC.offerInput(channelID: p.channel, initiatorID: p.low, responderID: p.high, offerID: offerID,
                                                   baseEpoch: 0x0304, kemPublicKey: kem, dhPublicKey: dh, padRef: ref))
        // A field of the wrong length gives no input at all: nothing ambiguous is ever tagged.
        for bad in [kem.dropLast(), kem + [0], Data()] {
            XCTAssertNil(PadMAC.offerInput(channelID: p.channel, initiatorID: p.high, responderID: p.low, offerID: offerID,
                                           baseEpoch: 0, kemPublicKey: bad, dhPublicKey: dh, padRef: ref))
            XCTAssertNil(PadMAC.acceptInput(channelID: p.channel, initiatorID: p.high, responderID: p.low, offerID: offerID,
                                            baseEpoch: 0, kemCiphertext: bad, dhPublicKey: dh, padRef: ref))
        }
        for bad in [dh.dropLast(), dh + [0], Data()] {
            XCTAssertNil(PadMAC.offerInput(channelID: p.channel, initiatorID: p.high, responderID: p.low, offerID: offerID,
                                           baseEpoch: 0, kemPublicKey: kem, dhPublicKey: bad, padRef: ref))
            XCTAssertNil(PadMAC.acceptInput(channelID: p.channel, initiatorID: p.high, responderID: p.low, offerID: offerID,
                                            baseEpoch: 0, kemCiphertext: kem, dhPublicKey: bad, padRef: ref))
        }
        for bad in [ct.dropLast(), ct + [0], Data()] {
            XCTAssertNil(PadMAC.textInput(channelID: p.channel, senderID: p.low, messageID: offerID, padRef: ref, timestamp: 0,
                                          ciphertext: bad))
        }
    }
}

// MARK: - Pad text inside a call alert

final class PadAlertTests: XCTestCase {
    let alice = LocalIdentity.generate()
    let bob = LocalIdentity.generate()
    let carol = LocalIdentity.generate()

    /// Alice and Bob paired, one rekey done (text needs a post-quantum epoch), and one of Bob's
    /// one-time keys in Alice's hands.
    private struct Setup {
        var a: Channel, b: Channel
        var target: SealTarget
        var bobKeys: OneTimeKeyStore
        var keyID: UInt32
    }

    private func setup() throws -> Setup {
        var a = try Channel.direct(local: alice, peer: bob.publicIdentity, name: "Bob")
        var b = try Channel.direct(local: bob, peer: alice.publicIdentity, name: "Alice")
        var sa = try XCTUnwrap(a.session), sb = try XCTUnwrap(b.session)
        guard case .reply(let accept) = try sb.receive(offer: try sa.offer(), channelID: b.id, localID: bob.id, peerID: alice.id) else {
            throw XCTSkip("offer ignored")
        }
        XCTAssertTrue(try sa.receive(accept: PQAccept(decoding: accept), channelID: a.id, localID: alice.id, peerID: bob.id))
        sb.peerUsed(epoch: sa.sendEpoch)
        a.apply(session: sa)
        b.apply(session: sb)
        var bobKeys = OneTimeKeyStore()
        let key = try XCTUnwrap(bobKeys.issue(to: alice.id).first)
        let target = try XCTUnwrap(SealTarget(identity: bob.publicIdentity, oneTimeKey: OneTimeKey(id: key.id, publicKey: key.publicKey),
                                              prekey: nil, epoch: try XCTUnwrap(a.session).currentKeys))
        return Setup(a: a, b: b, target: target, bobKeys: bobKeys, keyID: key.id)
    }

    private func processor(_ s: Setup) -> PacketProcessor {
        let store = s.bobKeys
        return PacketProcessor(local: bob, agreement: bob.keyAgreement(prekeys: { PrekeyStore() }, oneTimeKeys: { store }))
    }

    private func open(_ plaintext: Data, _ s: Setup, messageID: MessageID, channel: Channel? = nil) throws -> InboundPacket {
        let packet = try PacketBuilder(local: alice).seal(.callAlert, plaintext: plaintext, keys: (channel ?? s.a).keys,
                                                          messageID: messageID, group: channel?.kind == .group)
        var p = processor(s)
        let b = s.b
        return try p.process(packet, channelLookup: { _ in channel ?? b }, memberLookup: { _ in self.alice.publicIdentity },
                             pairSecret: { _, e in b.session?.keys(forEpoch: e)?.burstSecret })
    }

    /// The two books of Alice and Bob, with one confirmed text block.
    private func books() -> (alice: PadBook, bob: PadBook) {
        var rng = SplitMix64(seed: 99)
        let bytes = PadTests.bytes(384, &rng)
        var a = PadBook(localIsLow: PadBook.isLow(local: alice.id, peer: bob.id), marker: Data())
        var b = PadBook(localIsLow: PadBook.isLow(local: bob.id, peer: alice.id), marker: Data())
        XCTAssertTrue(a.store(block: 1, bytes: bytes) && a.markSendUsable(1))
        XCTAssertTrue(b.store(block: 1, bytes: bytes) && b.markSendUsable(1))
        return (a, b)
    }

    /// Sealed with the pad, wrapped in protocol 2's own per-message layers, carried by a real
    /// packet, unwrapped by the shared decoder without any pad, and opened by the peer's book.
    func testPadTextTravelsInsideTheProtocol2Envelope() throws {
        let s = try setup()
        var pads = books()
        let messageID = MessageID.random(), timestamp = currentTimestamp()
        let padText = try pads.alice.sealText("north gate, now", channelID: s.a.id, senderID: alice.id, messageID: messageID,
                                              timestamp: timestamp)
        let alert = CallAlert(name: "Alice", timestamp: timestamp, padText: padText)
        let plain = try alert.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID)

        // pad_sealed in place of sealed_text, with the same envelope fields beside it.
        let fields = try TLVFields(plain)
        XCTAssertEqual(fields.all(.padSealed).count, 1)
        XCTAssertEqual(fields.first(.padSealed)?.count, 83 + 16)
        XCTAssertNil(fields.first(.sealedText), "never both")
        XCTAssertEqual(fields.first(.ephemeralKey)?.count, 32)
        XCTAssertEqual(fields.all(.envelope).count, 1)
        XCTAssertNil(plain.range(of: padText), "the pad text is sealed again, not carried bare")
        XCTAssertNil(plain.range(of: padText.suffix(16)))

        let inbound = try open(plain, s, messageID: messageID)
        guard case .callAlert(let received) = inbound.message else { return XCTFail() }
        XCTAssertEqual(received.padText, padText, "the decoder hands the 83 bytes on, untouched")
        XCTAssertNil(received.text, "and does not read them as text")
        XCTAssertEqual(received.timestamp, timestamp)
        XCTAssertEqual(inbound.openedKeyID, s.keyID, "the one-time key it was sealed to is reported, to be deleted")

        // Only the pad says whether it is genuine.
        XCTAssertEqual(pads.bob.openText(try XCTUnwrap(received.padText), channelID: s.b.id, senderID: alice.id,
                                         messageID: inbound.header.messageID, timestamp: received.timestamp),
                       .opened("north gate, now"))

        // Code that only wants the name still gets it, and learns nothing else.
        XCTAssertEqual(try CallAlert(decodingUnopened: plain).name, "Alice")
        XCTAssertNil(try CallAlert(decodingUnopened: plain).padText)
    }

    /// The protocol-2 text path is what it was: same fields, no pad tag, and a bare page is bare.
    func testProtocol2TextPathIsUnchanged() throws {
        let s = try setup()
        let messageID = MessageID.random()
        let alert = CallAlert(name: "Alice", timestamp: currentTimestamp(), text: "plain protocol 2")
        let fields = try TLVFields(try alert.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID))
        XCTAssertEqual(fields.records.map(\.tag), [Tag.name, .timestamp, .ephemeralKey, .envelope, .sealedText].map(\.rawValue))
        XCTAssertEqual(fields.first(.sealedText)?.count, "plain protocol 2".utf8.count + 16)

        let bare = CallAlert(name: "Alice", timestamp: 1234)
        XCTAssertEqual(try bare.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID), bare.encoded)
        XCTAssertEqual(try TLVFields(bare.encoded).records.map(\.tag), [Tag.name, .timestamp].map(\.rawValue))
        // An empty text is no text.
        XCTAssertEqual(try CallAlert(name: "Alice", timestamp: 1234, text: "")
            .encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID), bare.encoded)

        let inbound = try open(try alert.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID), s,
                               messageID: messageID)
        guard case .callAlert(let received) = inbound.message else { return XCTFail() }
        XCTAssertEqual(received.text, "plain protocol 2")
        XCTAssertNil(received.padText)
    }

    func testACallAlertNeverEncodesBothTextsOrAMalformedPadText() throws {
        let s = try setup()
        let messageID = MessageID.random()
        let padText = Data(repeating: 0x5A, count: 83)
        var both = CallAlert(name: "Alice", timestamp: 1, text: "also this", padText: padText)
        XCTAssertThrowsError(try both.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID)) {
            XCTAssertEqual($0 as? PadError, .twoTexts)
        }
        both.text = ""
        XCTAssertNoThrow(try both.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID))
        for count in [0, 1, 82, 84, 99, 256] {
            let alert = CallAlert(name: "Alice", timestamp: 1, padText: Data(repeating: 1, count: count))
            XCTAssertThrowsError(try alert.encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID), "\(count)") {
                XCTAssertEqual($0 as? PadError, .malformedPadText)
            }
        }
    }

    /// Received packets: both kinds of text at once, two pad texts, a pad text of another size,
    /// one sealed under the protocol-2 text key, a damaged one. All refused whole.
    func testDecodingRefusesWhatASenderMustNotSend() throws {
        let s = try setup()
        let messageID = MessageID.random()
        let padText = Data(repeating: 0x5A, count: 83)
        let good = try CallAlert(name: "Alice", timestamp: 1, padText: padText)
            .encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID)
        func decode(_ plain: Data, id: MessageID? = nil) throws -> CallAlert {
            let store = s.bobKeys, b = s.b
            return try CallAlert(decoding: plain, channelID: s.b.id, messageID: id ?? messageID, recipient: bob.senderID,
                                 sender: alice.publicIdentity,
                                 agreement: bob.keyAgreement(prekeys: { PrekeyStore() }, oneTimeKeys: { store }),
                                 pairSecret: { _, e in b.session?.keys(forEpoch: e)?.burstSecret })
        }
        XCTAssertEqual(try decode(good).padText, padText)
        let records = try TLV.decode(good)
        func with(_ extra: [TLVRecord], dropping tag: Tag? = nil) -> Data {
            TLV.encode(records.filter { $0.tag != tag?.rawValue } + extra)
        }
        let sealed = try XCTUnwrap(TLVFields(records: records).first(.padSealed))

        // Both sealed_text and pad_sealed: rejected, whichever would have opened.
        XCTAssertThrowsError(try decode(with([TLVRecord(.sealedText, Data(repeating: 7, count: 40))]))) {
            XCTAssertEqual($0 as? EPTTCore.DecodingError, .invalid("call alert with two texts"))
        }
        XCTAssertThrowsError(try decode(with([TLVRecord(.sealedText, sealed)])))
        // Two pad texts.
        XCTAssertThrowsError(try decode(with([TLVRecord(.padSealed, sealed)]))) {
            XCTAssertEqual($0 as? EPTTCore.DecodingError, .invalid("call alert with two texts"))
        }
        // A pad_sealed of any other size, refused before the envelope is opened.
        for wrong in [sealed.dropLast(), sealed + [0], Data(), Data(count: 16)] {
            XCTAssertThrowsError(try decode(with([TLVRecord(.padSealed, wrong)], dropping: .padSealed)), "\(wrong.count)") {
                XCTAssertEqual($0 as? EPTTCore.DecodingError, .invalid("pad text length"))
            }
        }
        // The same sealed bytes presented as a protocol-2 text do not open: another key.
        XCTAssertThrowsError(try decode(with([TLVRecord(.sealedText, sealed)], dropping: .padSealed)))
        // And a protocol-2 text presented as a pad text does not open either (its size is wrong
        // unless it is 83 bytes long, so try exactly that).
        let text83 = try CallAlert(name: "Alice", timestamp: 1, text: String(repeating: "a", count: 83))
            .encoded(sealingTextFor: s.target, channelID: s.a.id, messageID: messageID)
        let textSealed = try XCTUnwrap(TLVFields(text83).first(.sealedText))
        XCTAssertEqual(textSealed.count, 99)
        XCTAssertThrowsError(try decode(TLV.encode(try TLV.decode(text83).filter { $0.tag != Tag.sealedText.rawValue }
                                                   + [TLVRecord(.padSealed, textSealed)])))
        // Damaged, or under another message ID: the protocol-2 layer refuses it.
        var bent = sealed
        bent[10] ^= 1
        XCTAssertThrowsError(try decode(with([TLVRecord(.padSealed, bent)], dropping: .padSealed)))
        XCTAssertThrowsError(try decode(good, id: .random()))
        // Without its envelope there is nothing to open it with.
        XCTAssertThrowsError(try decode(with([], dropping: .envelope)))
        XCTAssertThrowsError(try decode(with([], dropping: .ephemeralKey)))
    }

    /// A pad belongs to one pair: pad fields on a talk group are rejected.
    func testPadTextOnAGroupChannelIsRejected() throws {
        let s = try setup()
        let keys = ChannelKeys.newGroup()
        let group = Channel(kind: .group, name: "Crew", keys: keys, members: [alice.id, carol.id])
        let messageID = MessageID.random()
        let padded = try CallAlert(name: "Alice", timestamp: currentTimestamp(), padText: Data(repeating: 3, count: 83))
            .encoded(sealingTextFor: s.target, channelID: group.id, messageID: messageID)
        XCTAssertThrowsError(try open(padded, s, messageID: messageID, channel: group)) {
            XCTAssertEqual($0 as? InboundError, .wrongChannelKind)
        }
        // The same alert with a protocol-2 text is fine there: it is the pad that is refused.
        let plain = try CallAlert(name: "Alice", timestamp: currentTimestamp(), text: "to the crew")
            .encoded(sealingTextFor: s.target, channelID: group.id, messageID: messageID)
        guard case .callAlert(let received) = try open(plain, s, messageID: messageID, channel: group).message else { return XCTFail() }
        XCTAssertEqual(received.text, "to the crew")
    }
}
