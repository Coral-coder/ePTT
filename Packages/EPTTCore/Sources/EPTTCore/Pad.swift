import Foundation

// Padlink 1: the one-time pad of one pair of phones (docs/PADLINK.md §3, §6.2, §7.1, §8).
//
// A pad is a set of 384-byte blocks that the two phones made together, face to face. Everything
// here follows from two rules:
//
//   - The role of every pad byte is fixed by where it sits. The block index says whether a block
//     keys link restarts (even) or texts (odd), the half says who may send with it, and the
//     offset inside a cell says whether a byte is a MAC key, a mask or keystream. A reference
//     only ever names a whole cell, so nothing a peer (or anyone else) sends can make keystream,
//     which a known plaintext reveals, serve as a key.
//   - No pad byte is used twice. A cell is handed out once and zeroed when it is spent; the
//     order in which link cells are taken only ever goes up, on both phones.
//
// `PadBook` is the only type in the package that holds pad bytes and can be written to disk.
// Sessions, messages and anything else that is copied into the app's state file, to the Apple
// Watch or to the notification extension carry only references, tags and counts.

/// What a block's bytes are for. Fixed by the block index, so both phones know it without
/// being told: even blocks key link restarts, odd blocks key texts (PADLINK.md §3).
public enum PadKind: String, Codable, Equatable {
    case link
    case text

    public init(block: UInt16) { self = block % 2 == 0 ? .link : .text }
}

/// Sizes of the pad's parts (PADLINK.md §3, §5.1, §8).
public enum PadGeometry {
    /// One block: the low phone's half, then the high phone's half.
    public static let blockLength = 384
    /// One phone's half of a block. A phone sends only with its own half.
    public static let halfLength = 192
    /// One cell. A half is two cells: cell 0 at offset 0 of the half, cell 1 at offset 96.
    public static let cellLength = 96
    public static let cellsPerHalf = 2
    /// Link cell: mask (32) ‖ offer_key (32) ‖ accept_key (32). Text cell: mac_key (32) ‖ stream (64).
    public static let keyLength = 32
    public static let streamLength = 64
    /// The longest text one cell can seal: a length byte and the text fill the 64 stream bytes.
    public static let maxTextBytes = 63
    /// pad_text = pad_ref (3) ‖ ct (64) ‖ tag (16).
    public static let padTextLength = 83
    /// A phone's contribution to a block crosses the optical channel in 16 chunks of 24 bytes.
    public static let chunkLength = 24
    public static let chunksPerBlock = 16
    /// The block digest two phones compare before a block may be used to send (§5.1).
    public static let digestLength = 8
}

/// A pad reference: which cell of the SENDER's half a message uses. Three bytes on the wire,
/// `block (u16, big-endian) ‖ cell (u8, 0 or 1)`. It carries no secret and may be stored anywhere.
public struct PadRef: Hashable, Comparable, Codable, CustomStringConvertible {
    public static let encodedLength = 3

    public let block: UInt16
    public let cell: UInt8

    /// Nil unless `cell` is 0 or 1: there is no other cell, and a reference that named one
    /// would have to be mapped onto bytes that belong to something else.
    public init?(block: UInt16, cell: UInt8) {
        guard cell < UInt8(PadGeometry.cellsPerHalf) else { return nil }
        self.block = block
        self.cell = cell
    }

    /// Nil unless `data` is exactly three bytes and the cell is 0 or 1.
    public init?(encoded data: Data) {
        guard data.count == PadRef.encodedLength else { return nil }
        let b = [UInt8](data)
        self.init(block: UInt16(b[0]) << 8 | UInt16(b[1]), cell: b[2])
    }

    public var encoded: Data { Data([UInt8(block >> 8), UInt8(block & 0xff), cell]) }

    public var kind: PadKind { PadKind(block: block) }

    /// Ordered by (block, cell): the order in which link cells are taken and accepted.
    public static func < (lhs: PadRef, rhs: PadRef) -> Bool {
        (lhs.block, lhs.cell) < (rhs.block, rhs.cell)
    }

    public var description: String { "\(block).\(cell)" }

    private enum CodingKeys: String, CodingKey { case block, cell }

    /// A stored reference is checked like one from the wire: a state file must not be able to
    /// name a third cell either.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let ref = PadRef(block: try c.decode(UInt16.self, forKey: .block),
                               cell: try c.decode(UInt8.self, forKey: .cell)) else {
            throw DecodingError.invalid("pad reference cell")
        }
        self = ref
    }
}

/// One link cell, bytes included: what a single pad-mixed exchange consumes (PADLINK.md §7.1).
///
/// Deliberately not `Codable`, and it prints nothing of its bytes: it lives for the length of
/// one function call (make or check a tag, mix the mask) and must never be put in a session, a
/// message or a log. The pad book keeps the bytes until the cell is spent.
public struct PadLinkCell: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let ref: PadRef
    /// XORed into the new root.
    public let mask: Data
    /// Poly1305 key for the offer's tag. One message only.
    public let offerKey: Data
    /// Poly1305 key for the accept's tag. One message only.
    public let acceptKey: Data

    init?(ref: PadRef, bytes: [UInt8]) {
        guard bytes.count == PadGeometry.cellLength else { return nil }
        self.ref = ref
        mask = Data(bytes[0..<32])
        offerKey = Data(bytes[32..<64])
        acceptKey = Data(bytes[64..<96])
    }

    public var description: String { "PadLinkCell(\(ref))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["ref": ref]) }
}

/// The exact byte strings the pad's one-time tags cover (PADLINK.md §7.1, §8), in one place so
/// that the ratchet, the text path and the Python reference all use the same definitions.
///
/// Every field has a fixed length, so the inputs cannot be read two ways, and the three labels
/// keep a tag from being moved between an offer, an accept and a text. The builders return nil
/// for a field of the wrong length instead of producing an input that could be.
///
/// Lengths: a channel ID is 16 bytes (`ChannelID.bytes`), an identity ID 16 (`IdentityID.bytes`),
/// a message or offer ID 8 (`MessageID.bytes`), a pad reference 3. The IDs are checked here too:
/// their own initialisers refuse any other length, but an ID read back from stored state is
/// not built through them, and one of the wrong length would move every field after it.
public enum PadMAC {
    /// The fixed-length fields every input starts with are the lengths they must be.
    private static func idsAreWellFormed(channelID: ChannelID, identities: [IdentityID], messageID: MessageID) -> Bool {
        channelID.bytes.count == 16 && identities.allSatisfy { $0.bytes.count == 16 } && messageID.bytes.count == 8
    }

    /// M_offer = v2("pad-offer") (18) ‖ channel_id (16) ‖ initiator_id (16) ‖ responder_id (16)
    ///           ‖ offer_id (8) ‖ base_epoch (2) ‖ kem_public_key (1568) ‖ dh_public_key (32)
    ///           ‖ pad_ref (3): 1679 bytes.
    /// The cell is in the initiator's half. Timestamps are left out on purpose: a re-sent offer
    /// is stamped again and must still carry the same tag (one key, one message).
    public static func offerInput(channelID: ChannelID, initiatorID: IdentityID, responderID: IdentityID,
                                  offerID: MessageID, baseEpoch: UInt16, kemPublicKey: Data, dhPublicKey: Data,
                                  padRef: PadRef) -> Data? {
        guard kemPublicKey.count == PQKEM.publicKeyLength, dhPublicKey.count == 32,
              idsAreWellFormed(channelID: channelID, identities: [initiatorID, responderID], messageID: offerID) else {
            return nil
        }
        return exchangeInput(label: "pad-offer", channelID: channelID, initiatorID: initiatorID,
                             responderID: responderID, offerID: offerID, baseEpoch: baseEpoch,
                             kemValue: kemPublicKey, dhPublicKey: dhPublicKey, padRef: padRef)
    }

    /// M_accept = v2("pad-accept") (19) ‖ channel_id (16) ‖ initiator_id (16) ‖ responder_id (16)
    ///            ‖ offer_id (8) ‖ base_epoch (2) ‖ kem_ciphertext (1568) ‖ dh_public_key' (32)
    ///            ‖ pad_ref (3): 1680 bytes.
    /// `dhPublicKey` is the responder's. The reference is the offer's (the initiator's half).
    public static func acceptInput(channelID: ChannelID, initiatorID: IdentityID, responderID: IdentityID,
                                   offerID: MessageID, baseEpoch: UInt16, kemCiphertext: Data, dhPublicKey: Data,
                                   padRef: PadRef) -> Data? {
        guard kemCiphertext.count == PQKEM.ciphertextLength, dhPublicKey.count == 32,
              idsAreWellFormed(channelID: channelID, identities: [initiatorID, responderID], messageID: offerID) else {
            return nil
        }
        return exchangeInput(label: "pad-accept", channelID: channelID, initiatorID: initiatorID,
                             responderID: responderID, offerID: offerID, baseEpoch: baseEpoch,
                             kemValue: kemCiphertext, dhPublicKey: dhPublicKey, padRef: padRef)
    }

    private static func exchangeInput(label: String, channelID: ChannelID, initiatorID: IdentityID,
                                      responderID: IdentityID, offerID: MessageID, baseEpoch: UInt16,
                                      kemValue: Data, dhPublicKey: Data, padRef: PadRef) -> Data {
        var d = Primitives.v2(label)
        d.append(channelID.bytes)
        d.append(initiatorID.bytes)
        d.append(responderID.bytes)
        d.append(offerID.bytes)
        d.appendBE(baseEpoch)
        d.append(kemValue)
        d.append(dhPublicKey)
        d.append(padRef.encoded)
        return d
    }

    /// The text input = v2("pad-text") (17) ‖ channel_id (16) ‖ sender_id (16) ‖ message_id (8)
    ///                  ‖ pad_ref (3) ‖ timestamp (8, ms) ‖ ct (64): 132 bytes.
    /// `senderID` is the sealing phone's full identity ID; `timestamp` the CALL_ALERT's own.
    public static func textInput(channelID: ChannelID, senderID: IdentityID, messageID: MessageID, padRef: PadRef,
                                 timestamp: UInt64, ciphertext: Data) -> Data? {
        guard ciphertext.count == PadGeometry.streamLength,
              idsAreWellFormed(channelID: channelID, identities: [senderID], messageID: messageID) else { return nil }
        var d = Primitives.v2("pad-text")
        d.append(channelID.bytes)
        d.append(senderID.bytes)
        d.append(messageID.bytes)
        d.append(padRef.encoded)
        d.appendBE(timestamp)
        d.append(ciphertext)
        return d
    }
}

public enum PadError: Error, Equatable {
    /// There is nothing to seal. (A call alert without text is a bare page and uses no pad.)
    case emptyText
    /// More than 63 bytes of UTF-8. A pad text is never truncated: the person is told instead.
    case textTooLong
    /// No fresh text cell in a send-usable block. The text is then not sent at all: there is no
    /// fallback to another kind of text.
    case noFreshTextCell
    /// A call alert was given both a protocol-2 text and a pad text. It carries one or neither.
    case twoTexts
    /// The pad text handed to a call alert is not the 83 bytes `PadBook.sealText` makes.
    case malformedPadText
}

/// What became of a received pad text (PADLINK.md §8, Receiver).
public enum PadTextResult: Equatable {
    /// The tag verified and the text is well-formed. Show it, labelled "one-time pad".
    case opened(String)
    /// The cell it names was already spent here: a second copy of a message. Drop it silently.
    case duplicate
    /// Anything else. Show the call alert with "a one-time-pad message could not be opened".
    case failed
}

/// The offer a link cell is reserved for. No secret in it.
public struct PadReservation: Codable, Equatable {
    public let offerID: MessageID
    public let ref: PadRef
}

/// Numbers for the contact page. No secret in them: they may go into UI snapshots.
public struct PadCounts: Codable, Equatable {
    /// Blocks held, usable for sending or not.
    public var blocks: Int
    /// Blocks whose digest the peer confirmed: the ones this phone may send with.
    public var sendUsableBlocks: Int
    /// Link cells this phone can still take: how many restarts it can start.
    public var freshLinkCells: Int
    /// Text cells this phone can still take: how many pad texts it can send.
    public var freshTextCells: Int

    public init(blocks: Int = 0, sendUsableBlocks: Int = 0, freshLinkCells: Int = 0, freshTextCells: Int = 0) {
        self.blocks = blocks
        self.sendUsableBlocks = sendUsableBlocks
        self.freshLinkCells = freshLinkCells
        self.freshTextCells = freshTextCells
    }
}

/// One contact's one-time pad on this phone (PADLINK.md §3, §6.2).
///
/// A pure value: every mutating method changes memory only. The app owns persistence, and the
/// one rule it must keep is in each method's comment: **what has to be on disk before anything
/// derived from the bytes leaves the phone.** If that write fails, nothing is sent. Then a crash,
/// a lost write or a reload of the last written copy can waste a cell but never issue one twice.
///
/// This is the only `Codable` type that holds pad bytes. It belongs in the pad file of §6.1 and
/// nowhere else: not in the state file, not in what is sent to the Apple Watch or shared with
/// the notification extension. It prints nothing of its bytes.
public struct PadBook: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Whether this phone's identity ID sorts below the peer's. The low phone owns bytes
    /// 0 ..< 192 of every block, the high phone bytes 192 ..< 384.
    public let localIsLow: Bool
    /// The install marker of §6.1, copied into the file so that a pad restored from a backup or
    /// copied from another install can be recognised and deleted before any use.
    public let marker: Data

    struct Block: Codable, Equatable {
        let index: UInt16
        /// Always 384 bytes. A spent cell's 96 bytes are zero.
        var bytes: Data
        /// The peer showed a digest of its stored copy equal to ours (§5.3).
        var sendUsable: Bool
        /// The peer showed a different digest: this phone never sends with the block (§5.2 rule 6).
        var dead: Bool
        /// One bit per cell, by position in the block: bit 0 and 1 are the low half's cells 0
        /// and 1, bit 2 and 3 the high half's.
        var spent: UInt8
        /// The block digest shown to the peer, if the exchange stored one with the block.
        var digest: Data?

        var kind: PadKind { PadKind(block: index) }

        func isSpent(_ slot: Int) -> Bool { spent & (1 << UInt8(slot & 3)) != 0 }

        /// The 96 bytes of a cell, or nil if it is spent, or all zero (a cell must never be used
        /// in that state: a zero stream would send the text itself, and a zero key gives the same
        /// tag for every message).
        func cell(_ slot: Int) -> [UInt8]? {
            guard !isSpent(slot), bytes.count == PadGeometry.blockLength else { return nil }
            let start = bytes.startIndex + (slot & 3) * PadGeometry.cellLength
            let cell = [UInt8](bytes[start ..< start + PadGeometry.cellLength])
            var any: UInt8 = 0
            for byte in cell { any |= byte }
            return any == 0 ? nil : cell
        }

        /// Zeroes a cell and marks it spent. Safe to repeat.
        mutating func spend(_ slot: Int) {
            guard bytes.count == PadGeometry.blockLength else { return }
            let start = bytes.startIndex + (slot & 3) * PadGeometry.cellLength
            bytes.resetBytes(in: start ..< start + PadGeometry.cellLength)
            spent |= 1 << UInt8(slot & 3)
        }
    }

    /// The layout of the pad file this code reads and writes. A file that says anything else is
    /// refused whole (it is from a build that knows more than this one), never guessed at.
    static let fileVersion = 1
    private var version = PadBook.fileVersion

    /// Ascending by index.
    private var blocks: [Block] = []
    /// The link cell held for our pending offer, if any. At most one.
    public private(set) var reservation: PadReservation?
    /// The highest link cell this phone has ever taken for an offer. Kept when blocks go.
    private var linkTaken: PadRef?
    /// The highest link cell accepted from the peer. Kept when blocks go.
    private var peerLinkAccepted: PadRef?
    /// The highest block index ever stored here. Kept when blocks go: an index is never reused.
    private var highestStored: UInt16?

    public init(localIsLow: Bool, marker: Data) {
        self.localIsLow = localIsLow
        self.marker = Data(marker)
    }

    /// Of two phones, the one whose identity ID sorts lower (as unsigned bytes) is the low phone.
    public static func isLow(local: IdentityID, peer: IdentityID) -> Bool { local < peer }

    // MARK: Blocks

    /// Adds block `index`. Returns false, changing nothing, unless `bytes` is exactly 384 bytes
    /// that are not all zero, and `index` is above every index this book has ever held: an index
    /// is never written a second time, not even after its block was dropped. `digest` is the
    /// 8-byte block digest of §5.1 if the caller wants it kept with the block.
    ///
    /// Before the block's digest is shown to the peer (§5.2 rule 5), the book must be on disk:
    /// the peer will send with the block as soon as it has read the digest.
    public mutating func store(block index: UInt16, bytes: Data, digest: Data? = nil) -> Bool {
        guard bytes.count == PadGeometry.blockLength, !Poly1305.isAllZero(bytes) else { return false }
        if let digest, digest.count != PadGeometry.digestLength { return false }
        if let top = highestStored, index <= top { return false }
        blocks.append(Block(index: index, bytes: Data([UInt8](bytes)), sendUsable: false, dead: false, spent: 0,
                            digest: digest.map { Data($0) }))
        highestStored = index
        return true
    }

    /// Records that the peer confirmed block `index` (its digest of a stored block equals ours):
    /// from now on this phone may send with its half. False if the block is not held or is dead.
    ///
    /// Write the book before sending with the block. (Losing this write is harmless: the block
    /// is then only used for receiving.)
    public mutating func markSendUsable(_ index: UInt16) -> Bool {
        guard let at = position(of: index), !blocks[at].dead else { return false }
        blocks[at].sendUsable = true
        return true
    }

    /// Records that the peer showed a different digest for block `index`: this phone never sends
    /// with it. False, changing nothing, if the block is not held or was already confirmed (two
    /// digests that matched once describe the same stored block; a later mismatch is a misread).
    public mutating func markDead(_ index: UInt16) -> Bool {
        guard let at = position(of: index), !blocks[at].sendUsable else { return false }
        blocks[at].dead = true
        return true
    }

    public func holds(_ index: UInt16) -> Bool { position(of: index) != nil }

    /// The digest stored with block `index`, if there is one.
    public func digest(of index: UInt16) -> Data? { position(of: index).flatMap { blocks[$0].digest } }

    /// Deletes every block below `floor`: the peer no longer holds them (§5.2 rule 6), so
    /// nothing sealed with them could be opened. Returns how many went. The high-water marks
    /// stay, and a link cell reserved in a deleted block is gone with it: `reservedLinkCell`
    /// then returns nil and the offer that named it has to be dropped (§6.3).
    @discardableResult
    public mutating func dropBlocks(below floor: UInt16) -> Int {
        let before = blocks.count
        blocks.removeAll { $0.index < floor }
        if let held = reservation, held.ref.block < floor { reservation = nil }
        return before - blocks.count
    }

    public var highestIndex: UInt16? { blocks.last?.index }
    public var lowestIndex: UInt16? { blocks.first?.index }

    /// The round an exchange starts with (§5.2 rule 1): the smallest even number above every
    /// block index this book has held, so every exchange begins with a link block and no index
    /// comes round again. 0 for a book that never held a block; nil when the 16-bit index space
    /// is used up.
    public var nextRound: UInt16? {
        guard let top = highestStored else { return 0 }
        let next = UInt32(top) + (top % 2 == 0 ? 2 : 1)
        return next <= UInt32(UInt16.max) ? UInt16(next) : nil
    }

    private func position(of index: UInt16) -> Int? { blocks.firstIndex { $0.index == index } }

    /// Where a cell of our half, or of the peer's, sits in a block (see `Block.spent`).
    private func ownSlot(_ cell: UInt8) -> Int { (localIsLow ? 0 : 2) + Int(cell & 1) }
    private func peerSlot(_ cell: UInt8) -> Int { (localIsLow ? 2 : 0) + Int(cell & 1) }

    /// Fresh cells of our half in send-usable blocks of one kind, lowest first; link cells only
    /// above the highest this phone has taken before.
    private func takeable(_ kind: PadKind) -> [PadRef] {
        var refs: [PadRef] = []
        for block in blocks where block.kind == kind && block.sendUsable {
            for cell in UInt8(0) ..< UInt8(PadGeometry.cellsPerHalf) {
                guard let ref = PadRef(block: block.index, cell: cell), block.cell(ownSlot(cell)) != nil else { continue }
                if kind == .link, let taken = linkTaken, ref <= taken { continue }
                refs.append(ref)
            }
        }
        return refs
    }

    // MARK: Our half, link cells (fresh → reserved → spent)

    /// Takes a link cell for the offer `offerID`: the lowest fresh one of a send-usable link
    /// block that is above every link cell this phone has taken before. Link cells are taken in
    /// increasing (block, cell) order and never handed out again, used or not.
    ///
    /// At most one cell is reserved at a time. For the offer that already holds the reservation
    /// this returns the same cell; while another offer holds it, nil. Nil also when no cell is
    /// left to take.
    ///
    /// **Write the book before the offer is sent.** If the write fails, send nothing. The cell's
    /// bytes stay here; the session's pending offer keeps only `pad_ref` and `pad_tag`.
    public mutating func reserveLinkCell(for offerID: MessageID) -> PadLinkCell? {
        if let held = reservation {
            return held.offerID == offerID ? reservedLinkCell(for: offerID) : nil
        }
        guard let ref = takeable(.link).first, let at = position(of: ref.block),
              let bytes = blocks[at].cell(ownSlot(ref.cell)), let cell = PadLinkCell(ref: ref, bytes: bytes) else {
            return nil
        }
        reservation = PadReservation(offerID: offerID, ref: ref)
        linkTaken = ref
        return cell
    }

    /// The cell reserved for `offerID`, bytes intact, to check the accept's tag and mix the
    /// mask. Changes nothing. Nil if this offer holds no reservation or the cell is gone; a
    /// pending pad offer whose cell is not intact has to be dropped (§6.3).
    public func reservedLinkCell(for offerID: MessageID) -> PadLinkCell? {
        guard let held = reservation, held.offerID == offerID, let at = position(of: held.ref.block),
              blocks[at].kind == .link, let bytes = blocks[at].cell(ownSlot(held.ref.cell)) else { return nil }
        return PadLinkCell(ref: held.ref, bytes: bytes)
    }

    /// Ends the reservation of `offerID`: the cell is zeroed and marked spent. Call it when the
    /// accept verified (after the session is written), and when the offer is dropped for any
    /// reason: its `offer_key` has authenticated a message, so the cell is never issued again.
    /// Also the launch tidy-up for a reservation whose offer the session no longer holds
    /// (`reservation` says which). Does nothing, and returns false, if `offerID` holds none.
    ///
    /// Write the book afterwards. Losing that write is harmless: the cell stays reserved, the
    /// tidy-up spends it at the next launch, and it can be taken by no other offer meanwhile.
    @discardableResult
    public mutating func spendReserved(offerID: MessageID) -> Bool {
        guard let held = reservation, held.offerID == offerID else { return false }
        if let at = position(of: held.ref.block) { blocks[at].spend(ownSlot(held.ref.cell)) }
        reservation = nil
        return true
    }

    // MARK: The peer's half, link cells (fresh → spent)

    /// The peer's link cell a received offer names, to check its tag. **Changes nothing**, so a
    /// forged reference cannot burn pad. Nil unless all of this holds: the block is held and is
    /// a link block; the cell is fresh; and the reference is above the highest link cell already
    /// accepted from the peer (an offer its sender abandoned stops being usable as soon as a
    /// later one is accepted).
    public func peerLinkCell(_ ref: PadRef) -> PadLinkCell? {
        guard ref.kind == .link, let at = position(of: ref.block) else { return nil }
        if let accepted = peerLinkAccepted, ref <= accepted { return nil }
        guard let bytes = blocks[at].cell(peerSlot(ref.cell)) else { return nil }
        return PadLinkCell(ref: ref, bytes: bytes)
    }

    /// Spends the peer's link cell `ref`: zeroed, marked, and the highest accepted reference
    /// raised to it. Call it only once the offer's `pad_tag` verified, and then whatever happens
    /// next: a cell is spent on MAC success even if a later check fails. Safe to repeat, which
    /// the launch tidy-up relies on (a cell named by the session's stored accept is spent if it
    /// is not). Returns whether anything changed.
    ///
    /// Order on the responder (§6.3): the session is written first, then this and the book,
    /// **and only then is the accept sent.** If the book cannot be written, send nothing.
    @discardableResult
    public mutating func spendPeerLinkCell(_ ref: PadRef) -> Bool {
        guard ref.kind == .link else { return false }
        var changed = false
        if let at = position(of: ref.block), !blocks[at].isSpent(peerSlot(ref.cell)) {
            blocks[at].spend(peerSlot(ref.cell))
            changed = true
        }
        if peerLinkAccepted.map({ $0 < ref }) ?? true {
            peerLinkAccepted = ref
            changed = true
        }
        return changed
    }

    // MARK: Pad text (PADLINK.md §8)

    /// Seals `text` with the lowest fresh text cell of a send-usable block and returns the
    /// 83-byte `pad_text = pad_ref ‖ ct ‖ tag`. The cell is zeroed and spent before this returns.
    ///
    ///     plain = len (u8, 1…63) ‖ text ‖ zeros to 64 bytes
    ///     ct    = plain XOR stream
    ///     tag   = Poly1305(mac_key, PadMAC.textInput(…, ct))
    ///
    /// `senderID` is this phone's identity ID, `messageID` the packet's, `timestamp` the
    /// CALL_ALERT's own timestamp field: all three are fixed here and must be the ones sent.
    /// Throws `PadError.emptyText`, `.textTooLong` (over 63 bytes of UTF-8; never truncated) or
    /// `.noFreshTextCell`; nothing changes then.
    ///
    /// **Write the book before the packet is built or sent.** If the write fails, throw the
    /// result away: nothing derived from the cell may leave the phone. A text is sealed once;
    /// the identical packet goes down every delivery path, and a new tap is a new cell.
    public mutating func sealText(_ text: String, channelID: ChannelID, senderID: IdentityID, messageID: MessageID,
                                  timestamp: UInt64) throws -> Data {
        let utf8 = [UInt8](text.utf8)
        guard !utf8.isEmpty else { throw PadError.emptyText }
        guard utf8.count <= PadGeometry.maxTextBytes else { throw PadError.textTooLong }
        guard let ref = takeable(.text).first, let at = position(of: ref.block),
              var cell = blocks[at].cell(ownSlot(ref.cell)) else { throw PadError.noFreshTextCell }
        defer { PadBook.wipe(&cell) }

        var plain = [UInt8](repeating: 0, count: PadGeometry.streamLength)
        plain[0] = UInt8(utf8.count)
        plain.replaceSubrange(1 ..< 1 + utf8.count, with: utf8)
        let ciphertext = Data(zip(plain, cell[PadGeometry.keyLength...]).map { $0 ^ $1 })
        PadBook.wipe(&plain)
        // (The input exists whenever the ciphertext is 64 bytes, which it is.)
        guard let input = PadMAC.textInput(channelID: channelID, senderID: senderID, messageID: messageID, padRef: ref,
                                           timestamp: timestamp, ciphertext: ciphertext) else {
            throw PadError.noFreshTextCell
        }
        let tag = Poly1305.tag(key: Data(cell[..<PadGeometry.keyLength]), message: input)
        blocks[at].spend(ownSlot(ref.cell))
        return ref.encoded + ciphertext + tag
    }

    /// Opens a received `pad_text`, to the letter of §8 "Receiver". `senderID` is the PEER's
    /// identity ID; `channelID`, `messageID` and `timestamp` are the packet's and the
    /// CALL_ALERT's, as received.
    ///
    /// 1. Anything but 83 bytes: `.failed`, before any work.
    /// 2. The reference must name a text block this phone holds, cell 0 or 1: else `.failed`.
    ///    The cell is in the peer's half. If this phone already spent it: `.duplicate`.
    /// 3. The tag is checked. Wrong: `.failed`, and nothing has changed, so forged references
    ///    cannot burn pad.
    /// 4. Right: the cell is spent (zeroed and marked), whatever follows.
    /// 5. The text must be 1 to 63 bytes, zero-padded, valid UTF-8: else `.failed`.
    ///
    /// The age limit on the timestamp is the caller's job: apply the call alert's limit to this
    /// same `timestamp` after `.opened` (it is authentic then). So is the label: a text is shown
    /// as "one-time pad" only because this returned `.opened`.
    ///
    /// Write the book whenever it changed (it is `Equatable`: compare with a copy), and show the
    /// text only after that write, or the same message can be shown again after a crash.
    public mutating func openText(_ padText: Data, channelID: ChannelID, senderID: IdentityID, messageID: MessageID,
                                  timestamp: UInt64) -> PadTextResult {
        guard padText.count == PadGeometry.padTextLength else { return .failed }
        let wire = [UInt8](padText)
        guard let ref = PadRef(encoded: Data(wire[0..<3])), ref.kind == .text,
              let at = position(of: ref.block) else { return .failed }
        let slot = peerSlot(ref.cell)
        if blocks[at].isSpent(slot) { return .duplicate }
        guard var cell = blocks[at].cell(slot) else { return .failed }
        defer { PadBook.wipe(&cell) }
        let ciphertext = wire[3..<67], tag = Data(wire[67..<83])
        guard let input = PadMAC.textInput(channelID: channelID, senderID: senderID, messageID: messageID, padRef: ref,
                                           timestamp: timestamp, ciphertext: Data(ciphertext)),
              Poly1305.verify(tag: tag, key: Data(cell[..<PadGeometry.keyLength]), message: input) else {
            return .failed
        }
        // Authentic: the peer sealed exactly this. The cell is spent whatever the checks below say.
        blocks[at].spend(slot)
        var plain = zip(ciphertext, cell[PadGeometry.keyLength...]).map { $0 ^ $1 }
        defer { PadBook.wipe(&plain) }
        let length = Int(plain[0])
        // Every byte after the text must be zero. All of them are looked at, the same way
        // whatever the length says: `padding` is all ones for the positions after the text.
        var stray: UInt8 = 0
        for i in 1 ..< plain.count {
            let padding = UInt8(truncatingIfNeeded: (length - i) >> (Int.bitWidth - 1))
            stray |= plain[i] & padding
        }
        guard (1 ... PadGeometry.maxTextBytes).contains(length), stray == 0,
              let text = PadBook.strictUTF8(plain[1 ..< 1 + length]) else { return .failed }
        return .opened(text)
    }

    /// The text of `bytes` if they are well-formed UTF-8, else nil. Decoding repairs whatever is
    /// malformed (with U+FFFD), so the bytes are well-formed exactly when they come back
    /// unchanged. This rests on the standard library alone: the same answer on every platform.
    private static func strictUTF8(_ bytes: ArraySlice<UInt8>) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        return text.utf8.elementsEqual(bytes) ? text : nil
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        for i in bytes.indices { bytes[i] = 0 }
    }

    // MARK: Counts

    /// What the contact page shows. Link cells count only if the ordering rule still lets this
    /// phone take them.
    public var counts: PadCounts {
        PadCounts(blocks: blocks.count, sendUsableBlocks: blocks.filter(\.sendUsable).count,
                  freshLinkCells: takeable(.link).count, freshTextCells: takeable(.text).count)
    }

    /// Enough for the contact's pad to become established on this phone (§7.3): at least four
    /// link cells it can still take, which is two link blocks.
    public var canEstablish: Bool { takeable(.link).count >= 4 }

    // MARK: Storage

    private enum CodingKeys: String, CodingKey {
        case version, localIsLow, marker, blocks, reservation, linkTaken, peerLinkAccepted, highestStored
    }

    /// A pad file is trusted no further than its shape can be checked: the version this code
    /// writes, blocks of the right size, in order, none above the recorded high-water index.
    /// Anything else throws, and a pad that cannot be read is unavailable for that run: never
    /// treated as empty, never overwritten (§6.1).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        guard version == PadBook.fileVersion else { throw DecodingError.invalid("pad file version") }
        localIsLow = try c.decode(Bool.self, forKey: .localIsLow)
        marker = try c.decode(Data.self, forKey: .marker)
        blocks = try c.decode([Block].self, forKey: .blocks)
        reservation = try c.decodeIfPresent(PadReservation.self, forKey: .reservation)
        linkTaken = try c.decodeIfPresent(PadRef.self, forKey: .linkTaken)
        peerLinkAccepted = try c.decodeIfPresent(PadRef.self, forKey: .peerLinkAccepted)
        highestStored = try c.decodeIfPresent(UInt16.self, forKey: .highestStored)
        var previous: UInt16?
        for i in blocks.indices {
            let block = blocks[i]
            guard block.bytes.count == PadGeometry.blockLength, block.spent < 16,
                  block.digest.map({ $0.count == PadGeometry.digestLength }) ?? true,
                  !(block.sendUsable && block.dead) else { throw DecodingError.invalid("pad block") }
            if let previous, block.index <= previous { throw DecodingError.invalid("pad block order") }
            previous = block.index
            // Zero means zero, whatever the file said.
            for slot in 0..<4 where block.isSpent(slot) { blocks[i].spend(slot) }
        }
        if let top = previous {
            guard let recorded = highestStored, recorded >= top else { throw DecodingError.invalid("pad high-water") }
        }
        guard linkTaken.map({ $0.kind == .link }) ?? true, peerLinkAccepted.map({ $0.kind == .link }) ?? true else {
            throw DecodingError.invalid("pad high-water")
        }
        if let held = reservation {
            guard held.ref.kind == .link, linkTaken.map({ $0 >= held.ref }) ?? false else {
                throw DecodingError.invalid("pad reservation")
            }
        }
    }

    // MARK: Nothing secret in print

    public var description: String {
        let n = counts
        return "PadBook(blocks: \(n.blocks), send-usable: \(n.sendUsableBlocks), link cells: \(n.freshLinkCells), "
            + "text cells: \(n.freshTextCells))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["counts": counts]) }
}

/// The block digest two phones show each other before a block may be used (PADLINK.md §5.1):
///
///     D(r) = SHA-256("NXTPTT pad block" ‖ card_low ‖ card_high ‖ r (u16) ‖ block r)[0 ..< 8]
///
/// with an all-zero result replaced by 00 00 00 00 00 00 00 01 (zero means "no digest" on the
/// wire). `cardLow` and `cardHigh` are the two contact cards exactly as exchanged in the
/// handshake, the low phone's first. Nil unless `block` is 384 bytes. No claim rests on the
/// hash: it only tells the two phones that they stored the same bytes.
public enum PadBlockDigest {
    public static func compute(cardLow: Data, cardHigh: Data, index: UInt16, block: Data) -> Data? {
        guard block.count == PadGeometry.blockLength else { return nil }
        let digest = Primitives.sha256(Primitives.label("NXTPTT pad block"), cardLow, cardHigh, Data.be(index), block)
            .prefix(PadGeometry.digestLength)
        return Poly1305.isAllZero(digest) ? Data([0, 0, 0, 0, 0, 0, 0, 1]) : Data(digest)
    }
}
