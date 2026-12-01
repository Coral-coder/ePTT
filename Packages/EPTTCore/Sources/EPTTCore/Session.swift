import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The pairwise session ratchet (PROTOCOL.md §5.3).
//
// Two paired devices share a root key that is replaced, never reused, by a fully ephemeral
// hybrid exchange: a fresh ML-KEM-1024 key pair and a fresh X25519 key pair on each side, both
// thrown away the moment the new root exists. Each root yields that epoch's channel key (control
// traffic) and burst secret (mixed into every voice envelope). Old roots are deleted, so:
//
//   - stealing a device later does not recover past epochs (forward secrecy), and
//   - an attacker who copied a device's state loses access again at the next rekey they don't
//     actively intercept (post-compromise security), and
//   - recording traffic now and breaking X25519 with a quantum computer later is not enough:
//     every epoch from 1 on also needs the ML-KEM-1024 secret (store-now-decrypt-later).
//
// Epoch 0 comes from the two static X25519 keys alone. It only carries the traffic needed to
// run the first exchange; no voice or text is ever sealed under it.
//
// Padlink (PADLINK.md §7) adds one thing: an exchange may also consume a link cell of the two
// phones' one-time pad. Its offer and accept then carry a one-time tag made with the cell, and
// the new root is XORed with 32 pad bytes that are never used again, so the keys from that epoch
// on no longer rest on ML-KEM or X25519. The cell's bytes pass through here for the length of one
// call and are never stored: a session holds only the cell's reference and the two tags, which
// are public. An exchange without a cell is protocol 2, byte for byte.

/// The keys one epoch of a pairwise session provides.
public struct EpochKeys: Codable, Equatable {
    public let epoch: UInt16
    /// Seals control packets on the direct channel at this epoch.
    public let channelKey: Data
    /// Mixed into every burst / text envelope between the two devices at this epoch.
    public let burstSecret: Data
    /// When a newer epoch replaced this one; it is deleted `PairSession.retention` later.
    public var retired: Date?

    static func derive(root: Data, epoch: UInt16, channelID: ChannelID) -> EpochKeys {
        let info = channelID.bytes + Data.be(epoch)
        return EpochKeys(epoch: epoch,
                         channelKey: Primitives.hkdf(ikm: root, salt: Data(), info: Primitives.v2("chan") + info),
                         burstSecret: Primitives.hkdf(ikm: root, salt: Data(), info: Primitives.v2("burst") + info),
                         retired: nil)
    }
}

/// The two Padlink fields of a PQ_OFFER or PQ_ACCEPT (PADLINK.md §7.1): `pad_ref` (0x58, three
/// bytes) and `pad_tag` (0x59, sixteen). They come as a pair or not at all. Half a pair has no
/// meaning, and reading it as "no pad" would let whoever removed one record turn a pad-mixed
/// exchange into a plain one, so it is refused where it is read and never written.
enum PadFields {
    /// Both, when both are set and the tag has a tag's length. Nil otherwise.
    static func pair(_ ref: PadRef?, _ tag: Data?) -> (ref: PadRef, tag: Data)? {
        guard let ref, let tag, tag.count == Poly1305.tagLength else { return nil }
        return (ref, tag)
    }

    /// Nil when the message has neither record. Throws unless it has exactly one of each, of
    /// the exact lengths, naming cell 0 or 1 of a link block.
    static func decode(_ f: TLVFields) throws -> (ref: PadRef, tag: Data)? {
        let refs = f.all(.padRef), tags = f.all(.padTag)
        if refs.isEmpty, tags.isEmpty { return nil }
        guard refs.count == 1, tags.count == 1, let ref = PadRef(encoded: refs[0]), ref.kind == .link,
              tags[0].count == Poly1305.tagLength else { throw DecodingError.invalid("pad fields") }
        return (ref, Data(tags[0]))
    }

    static func add(_ ref: PadRef?, _ tag: Data?, to b: inout TLVBuilder) {
        guard let pad = pair(ref, tag) else { return }
        b.add(.padRef, pad.ref.encoded)
        b.add(.padTag, pad.tag)
    }
}

/// PQ_OFFER (0x07): starts a rekey. Carries one-time public keys only.
public struct PQOffer: Equatable {
    public var offerID: MessageID
    public var baseEpoch: UInt16
    public var timestamp: UInt64
    public var kemPublicKey: Data
    public var dhPublicKey: Data
    /// Ed25519 over `restartInput`: an offer from the classical epoch 0 is signed, so a peer
    /// whose session is already post-quantum can tell a genuine restart (they lost their state,
    /// or reset the link) from one forged with a stolen or broken static X25519 key.
    public var signature: Data?
    /// Padlink: the link cell of the sender's half of the pad that this exchange consumes
    /// (PADLINK.md §7.1). Set together with `padTag` or not at all. Not a secret.
    public var padRef: PadRef?
    /// Padlink: Poly1305 under that cell's offer key over `PadMAC.offerInput`. The timestamp is
    /// not under it, so a re-sent offer carries the same tag: one key, one message.
    public var padTag: Data?

    /// The pad fields, when the offer has both. An offer made by this package has both or neither.
    public var padFields: (ref: PadRef, tag: Data)? { PadFields.pair(padRef, padTag) }

    public var encoded: Data {
        var b = unsignedFields
        b.addIfPresent(.signature, signature)
        // Beside the signature, not under it: what a restart signature covers is protocol 2's,
        // unchanged. The pad fields are bound by their own tag.
        PadFields.add(padRef, padTag, to: &b)
        return b.encoded
    }

    private var unsignedFields: TLVBuilder {
        var b = TLVBuilder()
        b.add(.timestamp, integer: timestamp)
        b.add(.ephemeralKey, dhPublicKey)
        b.add(.kemPublicKey, kemPublicKey)
        b.add(.offerID, offerID.bytes)
        b.add(.baseEpoch, integer: baseEpoch)
        return b
    }

    /// What a restart signature covers: the label, the channel, and every other field.
    public func restartInput(channelID: ChannelID) -> Data {
        Primitives.v2("restart") + channelID.bytes + unsignedFields.encoded
    }

    public mutating func signRestart(by identity: LocalIdentity, channelID: ChannelID) throws {
        signature = try identity.sign(restartInput(channelID: channelID))
    }

    public func hasValidRestartSignature(from peer: PublicIdentity, channelID: ChannelID) -> Bool {
        guard let signature else { return false }
        return peer.isValidSignature(signature, for: restartInput(channelID: channelID))
    }

    public init(offerID: MessageID, baseEpoch: UInt16, timestamp: UInt64, kemPublicKey: Data, dhPublicKey: Data,
                padRef: PadRef? = nil, padTag: Data? = nil) {
        self.offerID = offerID
        self.baseEpoch = baseEpoch
        self.timestamp = timestamp
        self.kemPublicKey = kemPublicKey
        self.dhPublicKey = dhPublicKey
        self.padRef = padRef
        self.padTag = padTag
    }

    public init(decoding data: Data) throws {
        let f = try TLVFields(data)
        timestamp = try f.requireUInt(.timestamp)
        dhPublicKey = try f.require(.ephemeralKey)
        kemPublicKey = try f.require(.kemPublicKey)
        offerID = try MessageID(bytes: try f.require(.offerID))
        baseEpoch = try f.requireUInt(.baseEpoch)
        signature = f.first(.signature)
        guard dhPublicKey.count == 32, kemPublicKey.count == PQKEM.publicKeyLength else {
            throw DecodingError.invalid("rekey offer keys")
        }
        let pad = try PadFields.decode(f)
        padRef = pad?.ref
        padTag = pad?.tag
    }
}

/// PQ_ACCEPT (0x08): completes a rekey.
public struct PQAccept: Equatable {
    public var offerID: MessageID
    public var baseEpoch: UInt16
    public var timestamp: UInt64
    public var kemCiphertext: Data
    public var dhPublicKey: Data
    /// Padlink: the answered offer's `pad_ref`, repeated (the cell is in the INITIATOR's half).
    /// Set together with `padTag` or not at all.
    public var padRef: PadRef?
    /// Padlink: Poly1305 under that cell's accept key over `PadMAC.acceptInput`. Timestamp
    /// excluded, so the stored accept can be stamped again and re-sent with the same tag.
    public var padTag: Data?

    /// The pad fields, when the accept has both.
    public var padFields: (ref: PadRef, tag: Data)? { PadFields.pair(padRef, padTag) }

    public var encoded: Data {
        var b = TLVBuilder()
        b.add(.timestamp, integer: timestamp)
        b.add(.ephemeralKey, dhPublicKey)
        b.add(.kemCiphertext, kemCiphertext)
        b.add(.offerID, offerID.bytes)
        b.add(.baseEpoch, integer: baseEpoch)
        PadFields.add(padRef, padTag, to: &b)
        return b.encoded
    }

    public init(offerID: MessageID, baseEpoch: UInt16, timestamp: UInt64, kemCiphertext: Data, dhPublicKey: Data,
                padRef: PadRef? = nil, padTag: Data? = nil) {
        self.offerID = offerID
        self.baseEpoch = baseEpoch
        self.timestamp = timestamp
        self.kemCiphertext = kemCiphertext
        self.dhPublicKey = dhPublicKey
        self.padRef = padRef
        self.padTag = padTag
    }

    public init(decoding data: Data) throws {
        let f = try TLVFields(data)
        timestamp = try f.requireUInt(.timestamp)
        dhPublicKey = try f.require(.ephemeralKey)
        kemCiphertext = try f.require(.kemCiphertext)
        offerID = try MessageID(bytes: try f.require(.offerID))
        baseEpoch = try f.requireUInt(.baseEpoch)
        guard dhPublicKey.count == 32, kemCiphertext.count == PQKEM.ciphertextLength else {
            throw DecodingError.invalid("rekey accept keys")
        }
        let pad = try PadFields.decode(f)
        padRef = pad?.ref
        padTag = pad?.tag
    }
}

public enum SessionError: Error, Equatable {
    /// The session is at the last epoch a 16-bit counter can number. It can't be rekeyed again
    /// (epochs never wrap); only a restart from epoch 0 starts a new chain.
    case epochExhausted
    /// A pad offer was asked for while an offer without pad is pending from the same epoch.
    /// The pending offer is not replaced behind the caller's back: drop it first
    /// (`dropPendingOffer`), which PADLINK.md §7.3 rule 3 tells an established phone to do.
    case offerPending
    /// The link cell handed over for a pad offer is not one a pad-mixed exchange can use (not a
    /// link cell, or zeroed). Nothing was made with it.
    case padCellUnusable
}

/// One side of a pairwise session. Contains secrets: persist it only where channel keys live.
public struct PairSession: Codable, Equatable {
    /// How long a replaced epoch's keys stay usable (relayed messages can take this long).
    public static let retention: TimeInterval = 24 * 3600
    /// At most this many old epochs are kept, however recent.
    public static let maxRetained = 8
    /// An unanswered offer is abandoned (and its private keys deleted) after this long.
    public static let offerLifetime: TimeInterval = 24 * 3600

    struct PendingOffer: Codable, Equatable {
        let offerID: MessageID
        let baseEpoch: UInt16
        let kemSeed: Data
        let kemPublicKey: Data
        let dhSeed: Data
        let created: Date
        /// Padlink: the link cell reserved for this offer in the pad book, and the tag made with
        /// its offer key when the offer was created. Public values, sent again unchanged with
        /// every re-send. The cell's bytes are NOT here and must never be: a session is copied
        /// into the state file, to the Apple Watch and to the notification extension. They stay
        /// in the pad book, reserved for this offer ID, until the accept verifies or the offer
        /// is dropped (PADLINK.md §6.2). Nil in an offer without pad, and in older state.
        var padRef: PadRef?
        var padTag: Data?

        /// Made with a link cell. Half a pair (only damaged state can hold one) counts as pad:
        /// such an offer can never complete, which is the safe way for it to fail.
        var isPad: Bool { padRef != nil || padTag != nil }
    }

    struct SentAccept: Codable, Equatable {
        let offerID: MessageID
        let plaintext: Data
        /// When we made this accept (our clock). An unconfirmed responder steps back only for an
        /// offer stamped after this moment. Nil in state written before this was recorded: such
        /// an accept gets no ordering check, as before.
        var answeredAt: Date?
        /// The timestamp the answered offer carried (their clock). A later offer of theirs is
        /// compared with this too: their clock against their own clock, so the order of two of
        /// their offers is told apart whatever the two phones' clocks disagree by. Nil in state
        /// written before this was recorded.
        var offerTimestamp: UInt64?
        /// Padlink: the peer's link cell the answered offer named, if it was a pad offer (the
        /// accept in `plaintext` carries it too, with its tag). The app spends that cell in the
        /// pad book once this session is on disk, and again at every launch if it is not spent
        /// (PADLINK.md §6.3). A reference, never the cell's bytes.
        var padRef: PadRef?
    }

    /// The newest epoch we hold keys for.
    public private(set) var epoch: UInt16
    /// The current root. Only the newest is ever kept.
    private var root: Data
    public private(set) var epochStarted: Date
    /// Newest last.
    private(set) var epochs: [EpochKeys]
    private var pending: PendingOffer?
    private var lastAccept: SentAccept?
    /// A responder's previous root, kept only until the initiator confirms the new epoch. If the
    /// initiator never got our accept and offers again from the old epoch, we step back to it.
    private var unconfirmedBase: Data?
    /// What `padEpoch` was before the answer that `unconfirmedBase` can undo. A step-back puts
    /// it back together with the root (PADLINK.md §7.1). Meaningful only beside
    /// `unconfirmedBase`; nil in older state, which had no pad epoch to restore.
    private var unconfirmedPadEpoch: UInt16?
    /// The epoch we seal with. A responder keeps sealing with the old epoch until the initiator
    /// shows it completed (by sending under the new one), so nothing is sent that the other
    /// side can't open yet.
    public private(set) var sendEpoch: UInt16
    /// The newest epoch a packet from the peer has authenticated under (`peerHeard`). Its keys
    /// are kept for as long as it stays the newest: if the two sides ever disagree about the
    /// current epoch, the side that is ahead can still open what the other sends, which is the
    /// only way to notice the split and repair it. Nil until the peer is heard, and in state
    /// written before this was recorded.
    public private(set) var heardEpoch: UInt16?
    /// Padlink: the epoch at which this session's chain of roots was last XORed with pad
    /// (PADLINK.md §7.1). Every later root is HKDF salted with its predecessor, so ordinary
    /// rekeys inherit it. Nothing clears it but a new session (`bootstrap`), and a responder's
    /// step-back, which puts back the value that went with the root it returns to. Nil for a
    /// session that never mixed pad, and in state written before Padlink.
    public private(set) var padEpoch: UInt16?

    /// Epoch 0 from the static X25519 keys: enough to run the first real exchange, nothing more.
    public static func bootstrap(local: LocalIdentity, peer: PublicIdentity, channelID: ChannelID,
                                 now: Date = Date()) throws -> PairSession {
        let shared = try local.sharedSecret(with: peer)
        let (lo, hi) = local.id < peer.id ? (local.id, peer.id) : (peer.id, local.id)
        let root = Primitives.hkdf(ikm: shared, salt: Primitives.v2("root0"), info: lo.bytes + hi.bytes)
        return PairSession(epoch: 0, root: root, epochStarted: now,
                           epochs: [EpochKeys.derive(root: root, epoch: 0, channelID: channelID)],
                           pending: nil, lastAccept: nil, unconfirmedBase: nil, sendEpoch: 0, heardEpoch: nil)
    }

    /// True once a post-quantum exchange has completed (epoch ≥ 1). Voice and text need this.
    public var isQuantumSafe: Bool { epoch >= 1 }

    /// Padlink: the keys this session SEALS with descend from a pad-mixed root (PADLINK.md §7.1).
    /// An initiator is pad-seeded the moment its pad accept verifies. A responder only once the
    /// initiator has been heard under the pad-mixed epoch (`peerUsed`): until then it still
    /// seals under the epoch before it. An established contact gets no voice, text or keys
    /// while this is false (§7.3 rule 2).
    ///
    /// By the letter of the specification, which errs on the quiet side: a responder that
    /// answers a second pad offer on a link that was already pad-seeded reads false until that
    /// answer is confirmed, although the epoch it still seals with descends from the earlier mix.
    public var isPadSeeded: Bool {
        guard let mixed = padEpoch else { return false }
        return sendEpoch >= mixed
    }

    public var currentKeys: EpochKeys { epochs[epochs.count - 1] }

    public func keys(forEpoch e: UInt16) -> EpochKeys? { epochs.last { $0.epoch == e } }

    public func channelKeys(channelID: ChannelID, epoch e: UInt16) -> ChannelKeys? {
        keys(forEpoch: e).flatMap { try? ChannelKeys(channelID: channelID, epoch: e, key: $0.channelKey) }
    }

    /// Keys to seal outgoing traffic with.
    public func sendingKeys(channelID: ChannelID) -> ChannelKeys {
        channelKeys(channelID: channelID, epoch: sendEpoch) ?? channelKeys(channelID: channelID, epoch: epoch)!
    }

    /// Every epoch's channel keys still held (for unshielding and opening).
    public func allChannelKeys(channelID: ChannelID) -> [ChannelKeys] {
        epochs.reversed().compactMap { try? ChannelKeys(channelID: channelID, epoch: $0.epoch, key: $0.channelKey) }
    }

    /// We already answered this offer (a re-send of it gets the same answer).
    public func hasAnswered(_ offerID: MessageID) -> Bool { lastAccept?.offerID == offerID }

    public var hasPendingOffer: Bool { pending != nil }

    // What the app needs to keep the pad book in step with the session (PADLINK.md §6.3). At
    // launch, and after any change of session:
    //   - the peer's cell `answeredPadRef` is spent if it is not (`PadBook.spendPeerLinkCell`);
    //   - a cell the book holds reserved for an offer other than `pendingOfferID` is spent
    //     (`PadBook.spendReserved`): its offer key has authenticated a message;
    //   - a pending pad offer (`pendingPadRef`) whose cell the book can no longer produce
    //     (`PadBook.reservedLinkCell(for:)` is nil) is dropped (`dropPendingOffer`).

    /// The ID of our pending offer, if there is one.
    public var pendingOfferID: MessageID? { pending?.offerID }
    /// The epoch our pending offer starts from.
    public var pendingOfferBaseEpoch: UInt16? { pending?.baseEpoch }
    /// The link cell of OUR half that our pending offer consumes; nil if it is an offer without
    /// pad (or there is none).
    public var pendingPadRef: PadRef? { pending?.padRef }
    /// Our pending offer was made with a link cell.
    public var hasPendingPadOffer: Bool { pending?.isPad ?? false }
    /// The ID of the offer we last answered (its accept is stored, to be sent again).
    public var answeredOfferID: MessageID? { lastAccept?.offerID }
    /// The link cell of the PEER's half that the offer we last answered consumed; nil if that
    /// offer had no pad.
    public var answeredPadRef: PadRef? { lastAccept?.padRef }

    /// Call when a packet sealed under `e` arrives from the peer: they hold that epoch.
    public mutating func peerUsed(epoch e: UInt16) {
        if e > sendEpoch, keys(forEpoch: e) != nil {
            sendEpoch = e
            if e == epoch {
                unconfirmedBase = nil
                unconfirmedPadEpoch = nil
            }
        }
    }

    /// Call when a packet from the peer authenticated under epoch `e`: records the newest epoch
    /// they were heard under. It only ever rises, and an epoch we hold no keys for is ignored
    /// (nothing can have authenticated under it).
    public mutating func peerHeard(epoch e: UInt16) {
        guard keys(forEpoch: e) != nil else { return }
        if let heard = heardEpoch, heard >= e { return }
        heardEpoch = e
    }

    /// The peer was last heard under an epoch older than the one we seal with: they may not be
    /// able to open what we send. (False until they have been heard at all.)
    public var peerIsBehind: Bool {
        guard let heard = heardEpoch else { return false }
        return heard < sendEpoch
    }

    /// Deletes expired epochs and abandoned offers.
    /// Epoch 0 is never deleted: it is derived from the two static keys, so deleting it buys no
    /// forward secrecy, and it is the only epoch under which a peer who lost its state (or reset
    /// the link) can reach us with a restart offer.
    /// The epoch the peer was last heard under is not deleted either, neither by age nor by the
    /// cap: while they still send under it, it is the one thing that lets us hear them. It goes
    /// the usual way once they are heard under a newer epoch.
    /// A pending PAD offer from epoch 0 is not abandoned, however old (PADLINK.md §7.2): it is
    /// the restart of a link that carries nothing until it completes, and every new attempt
    /// would cost another link cell of a pad that only a meeting in person refills. It ends
    /// when it is answered, when we answer the peer's offer, or when it is dropped
    /// (`dropPendingOffer`, a user reset). A pad offer from a later epoch keeps the usual life.
    public mutating func expire(now: Date = Date()) {
        let inUse = sendEpoch, heard = heardEpoch
        func mustKeep(_ e: UInt16) -> Bool { e == 0 || e == inUse || e == heard }
        epochs.removeAll { k in
            guard let retired = k.retired, !mustKeep(k.epoch) else { return false }
            return now.timeIntervalSince(retired) > PairSession.retention
        }
        while epochs.count > PairSession.maxRetained + 1,
              let i = epochs.firstIndex(where: { !mustKeep($0.epoch) }) {
            epochs.remove(at: i)
        }
        if let p = pending, now.timeIntervalSince(p.created) > PairSession.offerLifetime,
           !(p.isPad && p.baseEpoch == 0) { pending = nil }
    }

    // MARK: Rekey

    /// Starts a rekey (or returns the pending one, to retransmit).
    /// Throws `SessionError.epochExhausted` at the last epoch: there is no epoch to move to.
    ///
    /// A pending pad offer is returned like any other, with the reference and tag it was made
    /// with and the time of this call: a re-send needs no cell. A new offer made here has no
    /// pad; `padOffer` makes the other kind.
    public mutating func offer(now: Date = Date()) throws -> PQOffer {
        guard epoch < UInt16.max else { throw SessionError.epochExhausted }
        if let p = pending, p.baseEpoch == epoch { return try Self.message(for: p, now: now) }
        let kem = try PQKEM.generate()
        let dh = Curve25519.KeyAgreement.PrivateKey()
        let p = PendingOffer(offerID: .random(), baseEpoch: epoch, kemSeed: kem.seed, kemPublicKey: kem.publicKey,
                             dhSeed: dh.rawRepresentation, created: now)
        pending = p
        return PQOffer(offerID: p.offerID, baseEpoch: p.baseEpoch, timestamp: currentTimestamp(now),
                       kemPublicKey: p.kemPublicKey, dhPublicKey: dh.publicKey.rawRepresentation)
    }

    /// Starts a pad-mixed exchange (PADLINK.md §7.1, Initiator), or returns the pending pad
    /// offer to retransmit.
    ///
    /// The app first reserves a link cell for an offer ID of its choosing
    /// (`PadBook.reserveLinkCell(for:)`) and writes the pad file; then it calls this with that
    /// ID and cell, saves the session, and only then sends the offer. The tag
    ///
    ///     pad_tag = Poly1305(offer_key, PadMAC.offerInput(…))     initiator = us, responder = peer
    ///
    /// is computed here, once, and kept with the pending offer beside the cell's reference;
    /// `offer(now:)` re-sends both. The cell's bytes are used and forgotten: they stay in the
    /// pad book until the accept verifies or the offer is dropped.
    ///
    /// One key, one message. An offer key must never tag two offers, and a session that lost
    /// its pending offer (a crash before it was saved) cannot know that it made one. So the
    /// launch tidy-up of §6.3 has to run before this is called: a cell still reserved for an
    /// offer the session does not hold is spent, never handed in here a second time.
    ///
    /// - While a pad offer is pending from the current epoch, that offer is returned, whatever
    ///   ID and cell were passed (compare `offerID`): there is one offer at a time.
    /// - While an offer WITHOUT pad is pending from the current epoch this throws
    ///   `SessionError.offerPending` and changes nothing. Drop that offer first
    ///   (`dropPendingOffer`), as §7.3 rule 3 has an established phone do.
    /// - Throws `SessionError.padCellUnusable` for a cell that is not a usable link cell, or
    ///   whose offer key already tagged the offer this session still holds from an earlier
    ///   epoch (a second, different offer under it would be a second message under a one-time
    ///   key), and `SessionError.epochExhausted` at the last epoch.
    public mutating func padOffer(offerID: MessageID, cell: PadLinkCell, channelID: ChannelID, localID: IdentityID,
                                  peerID: IdentityID, now: Date = Date()) throws -> PQOffer {
        guard epoch < UInt16.max else { throw SessionError.epochExhausted }
        if let p = pending, p.baseEpoch == epoch {
            guard p.isPad else { throw SessionError.offerPending }
            return try Self.message(for: p, now: now)
        }
        guard Self.isUsable(cell) else { throw SessionError.padCellUnusable }
        // What is still pending here is an offer from another epoch, about to be replaced. If it
        // was made with this very cell, the cell's offer key has tagged it, and the offer made
        // below would be a different message under the same key. (No honest sequence gets
        // here: the session clears its pending offer whenever the epoch moves. State put back
        // together from two sources can.)
        if let stale = pending, stale.padRef == cell.ref { throw SessionError.padCellUnusable }
        let kem = try PQKEM.generate()
        let dh = Curve25519.KeyAgreement.PrivateKey()
        guard let input = PadMAC.offerInput(channelID: channelID, initiatorID: localID, responderID: peerID,
                                            offerID: offerID, baseEpoch: epoch, kemPublicKey: kem.publicKey,
                                            dhPublicKey: dh.publicKey.rawRepresentation, padRef: cell.ref) else {
            throw SessionError.padCellUnusable
        }
        let p = PendingOffer(offerID: offerID, baseEpoch: epoch, kemSeed: kem.seed, kemPublicKey: kem.publicKey,
                             dhSeed: dh.rawRepresentation, created: now, padRef: cell.ref,
                             padTag: Poly1305.tag(key: cell.offerKey, message: input))
        pending = p
        return try Self.message(for: p, now: now)
    }

    /// Gives up our pending offer, with or without pad, and deletes its private keys. Returns
    /// its ID, or nil if there was none.
    ///
    /// If it was a pad offer, its cell must not be used again: its offer key has authenticated
    /// a message. Spend it with `PadBook.spendReserved(offerID:)` (which does nothing for an
    /// offer that holds no cell) and write the pad file.
    @discardableResult
    public mutating func dropPendingOffer() -> MessageID? {
        let dropped = pending?.offerID
        pending = nil
        return dropped
    }

    /// The PQ_OFFER a pending offer stands for, stamped `now`. Its pad fields, if any, are the
    /// stored ones: the tag is never computed a second time.
    private static func message(for p: PendingOffer, now: Date) throws -> PQOffer {
        PQOffer(offerID: p.offerID, baseEpoch: p.baseEpoch, timestamp: currentTimestamp(now),
                kemPublicKey: p.kemPublicKey, dhPublicKey: try dhPublic(p.dhSeed), padRef: p.padRef, padTag: p.padTag)
    }

    /// A link cell whose three parts are all there and none of them zero. The pad book hands
    /// out no other kind; this is the last line of defence against mixing a zero mask (which
    /// would leave the root exactly protocol 2's) or tagging with a zero key (whose tag is 0
    /// for every message).
    private static func isUsable(_ cell: PadLinkCell) -> Bool {
        cell.ref.kind == .link && [cell.mask, cell.offerKey, cell.acceptKey].allSatisfy {
            $0.count == PadGeometry.keyLength && !Poly1305.isAllZero($0)
        }
    }

    public enum OfferResult: Equatable {
        /// Send this accept back (plaintext of a PQ_ACCEPT). The session advanced, unless this
        /// was a repeat of the offer already answered. If the offer was a pad offer, the peer's
        /// link cell it consumed is the session's `answeredPadRef`: spend it in the pad book
        /// after the session is saved and before the accept is sent.
        case reply(Data)
        /// Nothing to do (stale, older than the offer we already answered, or we win the
        /// tie-break).
        case ignore
    }

    /// Answers a peer's offer. When both sides offer at once, the offer of the identity that
    /// sorts lower stands and the other is ignored. The session changes only when this returns
    /// a new answer: not on `.ignore`, not on a repeat of the offer already answered, and not
    /// when it throws.
    ///
    /// Padlink (PADLINK.md §7.1 Responder, §7.3 rule 1). `padCell` is the peer's link cell
    /// that `offer.padRef` names, as `PadBook.peerLinkCell` returned it: nil if the offer has
    /// no pad fields or the book has no such fresh cell. `established` is whether this
    /// contact's pad is established on this phone. In this order:
    ///
    /// 1. The offer already answered gets its stored accept again, pad fields included, stamped
    ///    now. Nothing else is looked at: no pad check (its cell is spent by now), no rule.
    /// 2. An offer with pad fields is ignored unless `padCell` is that very cell and the tag
    ///    verifies under its offer key (`padOfferVerifies`). A failed check changes nothing, so
    ///    a forged reference cannot burn pad.
    /// 3. With `established`, an offer WITHOUT pad is answered only from an epoch at which this
    ///    session is pad-seeded: an ordinary rekey of a link that already rests on the pad. From
    ///    any other epoch, 0 included, it is ignored. And whatever `established` says, an
    ///    unconfirmed answer to a pad offer is never undone in favour of an offer without pad.
    /// 4. Then protocol 2, tie-break included. For a pad offer the new root is
    ///    `padRatchet(…)` over `padTranscript(…)`, and the accept carries the same `pad_ref`
    ///    with `pad_tag = Poly1305(accept_key, PadMAC.acceptInput(…))`.
    ///
    /// A cell is consumed only when this returns a NEW `.reply` to a pad offer, and that cell
    /// is then `answeredPadRef`. An offer whose tag verified but which was not answered (we win
    /// the tie-break, it is older than the one we answered, its key is malformed) leaves the
    /// cell fresh: it has to be answerable when it comes again.
    ///
    /// **Order of writes (§6.3).** After `.reply`: write the session durably; then, if
    /// `answeredPadRef` is not nil, `PadBook.spendPeerLinkCell` it and write the pad file; only
    /// then send the accept. If either write fails, send nothing. (Spending is safe to repeat,
    /// so the same three steps serve a re-sent accept: nothing changes and nothing is written.)
    /// If our own pending pad offer was replaced by this answer (`pendingOfferID` is nil
    /// afterwards), its reserved cell is spent too (`PadBook.spendReserved`).
    ///
    /// A restart (an offer from epoch 0 while we are past it) replaces the session before this
    /// is called. The app must run `padOfferVerifies`, its own established rule, and protocol
    /// 2's signature and timing checks BEFORE it does that, in that order (§7.1 step 3).
    public mutating func receive(offer: PQOffer, channelID: ChannelID, localID: IdentityID, peerID: IdentityID,
                                 padCell: PadLinkCell? = nil, established: Bool = false,
                                 now: Date = Date()) throws -> OfferResult {
        if let sent = lastAccept, sent.offerID == offer.offerID {
            // The same offer again: the same answer (no second encapsulation, no state change),
            // stamped now. A receiver drops messages older than two minutes, and the timestamp
            // is not in the transcript, so only a freshly stamped copy can still complete.
            // (Also the only answer an accept key may give: a second accept for the same cell
            // would be a second message under a one-time key.)
            return .reply(Self.restamped(sent.plaintext, now: now))
        }
        var cell: PadLinkCell?
        if offer.padRef != nil || offer.padTag != nil {
            guard let padCell, Self.padOfferVerifies(offer, cell: padCell, channelID: channelID, localID: localID,
                                                     peerID: peerID) else { return .ignore }
            cell = padCell
        }
        // Everything else happens on a copy that replaces the session only once there is an
        // answer to send. Stepping back and then failing (a malformed key in the offer) must not
        // leave a session that has dropped an epoch but would still hand out the accept for it.
        var next = self
        let result = try next.answer(offer, channelID: channelID, localID: localID, peerID: peerID, cell: cell,
                                     established: established, now: now)
        if case .reply = result { self = next }
        return result
    }

    /// Whether `offer` has pad fields that verify against `cell`: the cell is the one the offer
    /// names, a link cell, and `pad_tag` is Poly1305 under its offer key over M_offer with the
    /// peer as initiator and us as responder (PADLINK.md §7.1 step 2). False for an offer
    /// without pad fields, with half of them, or with no cell to check against.
    ///
    /// Pure: neither the session nor the pad is touched. `receive(offer:)` runs it itself; the
    /// app also calls it BEFORE replacing a session for a restart, so that a restart with a good
    /// signature and a bad pad never costs the session it would replace. A true result is also
    /// what makes the contact's pad established on this phone (§7.3).
    public static func padOfferVerifies(_ offer: PQOffer, cell: PadLinkCell?, channelID: ChannelID,
                                        localID: IdentityID, peerID: IdentityID) -> Bool {
        guard let pad = offer.padFields, let cell, cell.ref == pad.ref, isUsable(cell),
              let input = PadMAC.offerInput(channelID: channelID, initiatorID: peerID, responderID: localID,
                                            offerID: offer.offerID, baseEpoch: offer.baseEpoch,
                                            kemPublicKey: offer.kemPublicKey, dhPublicKey: offer.dhPublicKey,
                                            padRef: pad.ref) else { return false }
        return Poly1305.verify(tag: pad.tag, key: cell.offerKey, message: input)
    }

    /// `cell` is nil for an offer without pad, and the verified cell for a pad offer.
    private mutating func answer(_ offer: PQOffer, channelID: ChannelID, localID: IdentityID, peerID: IdentityID,
                                 cell: PadLinkCell?, established: Bool, now: Date) throws -> OfferResult {
        if offer.baseEpoch &+ 1 == epoch, sendEpoch < epoch, let base = unconfirmedBase {
            // Padlink, before anything else about stepping back: the epoch we would undo was
            // pad-mixed, and this offer has no pad. Never. Whoever can break the key exchange
            // knows the root we would return to and could forge exactly this offer; answering it
            // would take us off the pad while the initiator, completing our genuine accept,
            // believes the link is pad-seeded (PADLINK.md §7.3 rule 1).
            if cell == nil, padEpoch == epoch { return .ignore }
            // A different offer from the base we already answered from, and they have not
            // confirmed our answer. Step back only for an offer made AFTER the one we answered:
            // a late copy of an offer they have since abandoned (a relay record, a delayed push)
            // must not undo an exchange they may have completed. Two tests, either one enough to
            // ignore it. First against the answered offer's own timestamp: every transmission of
            // an offer is stamped when it is sent, and an offer is abandoned before the next one
            // is made, so by their own clock an abandoned offer is never stamped later than its
            // successor, however far the two phones' clocks are apart. Then against the moment we
            // answered (our clock), which also covers state that has no offer timestamp.
            // A genuinely newer offer is held off only while their clock still reads no later than
            // one of those two marks (it runs behind ours, or was set back); offers are re-sent
            // with a fresh timestamp, so it gets through once their clock has passed both.
            if let sent = lastAccept {
                if let answeredOffer = sent.offerTimestamp, offer.timestamp <= answeredOffer { return .ignore }
                if let answered = sent.answeredAt, offer.timestamp <= currentTimestamp(answered) { return .ignore }
            }
            // They never completed our last accept: undo that epoch and answer this offer instead.
            let undone = epoch
            epochs.removeAll { $0.epoch == undone }
            for i in epochs.indices where epochs[i].epoch == offer.baseEpoch { epochs[i].retired = nil }
            root = base
            epoch = offer.baseEpoch
            unconfirmedBase = nil
            // The root we are back on was last pad-mixed when it was, not when the undone epoch
            // was. (The peer's cell spent on the undone answer stays spent.)
            padEpoch = unconfirmedPadEpoch
            unconfirmedPadEpoch = nil
            // The undone epoch's number will be used again with other keys.
            if let heard = heardEpoch, heard > epoch { heardEpoch = nil }
        }
        guard offer.baseEpoch == epoch, epoch < UInt16.max else { return .ignore }
        // Padlink: once the pad is established, an offer without pad is an ordinary rekey of a
        // pad-seeded link or it is nothing. (After a step-back above, this asks about the epoch
        // we stepped back to.) So every change of epoch is pad-mixed or starts from a pad-seeded
        // epoch, and nobody who merely breaks the key exchange can move the link off the pad.
        if established, cell == nil, !isPadSeeded { return .ignore }
        if let p = pending, p.baseEpoch == epoch, localID < peerID { return .ignore }
        let kem = try PQKEM.encapsulate(to: offer.kemPublicKey)
        let dh = Curve25519.KeyAgreement.PrivateKey()
        let dhShared = try Primitives.x25519(privateKey: dh, publicKey: offer.dhPublicKey)
        var accept = PQAccept(offerID: offer.offerID, baseEpoch: offer.baseEpoch, timestamp: currentTimestamp(now),
                              kemCiphertext: kem.ciphertext, dhPublicKey: dh.publicKey.rawRepresentation)
        let newRoot: Data
        if let cell {
            // The cell is in the initiator's half: the reference is theirs, repeated.
            let transcript = Self.padTranscript(offer: offer, accept: accept, a: localID, b: peerID, padRef: cell.ref)
            guard let input = PadMAC.acceptInput(channelID: channelID, initiatorID: peerID, responderID: localID,
                                                 offerID: offer.offerID, baseEpoch: offer.baseEpoch,
                                                 kemCiphertext: accept.kemCiphertext, dhPublicKey: accept.dhPublicKey,
                                                 padRef: cell.ref),
                  let mixed = Self.padRatchet(root: root, kemSecret: kem.sharedSecret, dhSecret: dhShared,
                                              transcript: transcript, mask: cell.mask) else { return .ignore }
            accept.padRef = cell.ref
            accept.padTag = Poly1305.tag(key: cell.acceptKey, message: input)
            newRoot = mixed
        } else {
            let transcript = Self.transcript(offer: offer, accept: accept, a: localID, b: peerID)
            newRoot = Self.ratchet(root: root, kemSecret: kem.sharedSecret, dhSecret: dhShared, transcript: transcript)
        }
        let base = root, padEpochAtBase = padEpoch
        advance(to: newRoot, channelID: channelID, confirmed: false, now: now)
        unconfirmedBase = base
        unconfirmedPadEpoch = padEpochAtBase
        if cell != nil { padEpoch = epoch }
        pending = nil
        lastAccept = SentAccept(offerID: offer.offerID, plaintext: accept.encoded, answeredAt: now,
                                offerTimestamp: offer.timestamp, padRef: cell?.ref)
        return .reply(accept.encoded)
    }

    /// A stored accept with the timestamp replaced: same offer ID, base epoch, KEM ciphertext
    /// and X25519 key, so it completes to the same root. Pad fields are carried through as they
    /// are: the tag does not cover the timestamp, and is never made a second time.
    private static func restamped(_ plaintext: Data, now: Date) -> Data {
        guard var accept = try? PQAccept(decoding: plaintext) else { return plaintext }
        accept.timestamp = currentTimestamp(now)
        return accept.encoded
    }

    /// Completes our own offer. Returns false if it doesn't match (stale or a duplicate).
    ///
    /// Padlink (PADLINK.md §7.1, Initiator, on the accept). If our pending offer was made with a
    /// link cell, `padCell` is that cell, as `PadBook.reservedLinkCell(for:)` returns it. The
    /// accept must then carry the offer's `pad_ref` and a `pad_tag` that verifies under the
    /// cell's accept key, and this is checked before anything else touches the accept: before
    /// X25519, and before the ML-KEM private key sees the ciphertext. No cell, no pad fields,
    /// another reference, a wrong tag: false, and nothing has changed (the pending offer
    /// stands; the real accept can still complete it). An accept WITH pad fields for an offer
    /// that had none is refused the same way.
    ///
    /// `established` is whether this contact's pad is established on this phone. Then an offer
    /// of ours WITHOUT pad is completed only from an epoch at which the session is pad-seeded
    /// (§7.3 rule 1, our own side of it: such an offer should have been dropped when the pad
    /// became established, and whoever can break the key exchange could answer it).
    ///
    /// **Order of writes (§6.3).** After `true` for a pad offer: write the session durably;
    /// then `PadBook.spendReserved(offerID:)` and write the pad file; only then send anything
    /// under the new epoch.
    @discardableResult
    public mutating func receive(accept: PQAccept, channelID: ChannelID, localID: IdentityID, peerID: IdentityID,
                                 padCell: PadLinkCell? = nil, established: Bool = false,
                                 now: Date = Date()) throws -> Bool {
        guard let p = pending, p.offerID == accept.offerID, p.baseEpoch == accept.baseEpoch,
              accept.baseEpoch == epoch, epoch < UInt16.max else { return false }
        var mask: Data?
        if p.isPad {
            guard let ref = p.padRef, let cell = padCell, cell.ref == ref, Self.isUsable(cell),
                  let pad = accept.padFields, pad.ref == ref,
                  let input = PadMAC.acceptInput(channelID: channelID, initiatorID: localID, responderID: peerID,
                                                 offerID: p.offerID, baseEpoch: p.baseEpoch,
                                                 kemCiphertext: accept.kemCiphertext, dhPublicKey: accept.dhPublicKey,
                                                 padRef: ref),
                  Poly1305.verify(tag: pad.tag, key: cell.acceptKey, message: input) else { return false }
            mask = cell.mask
        } else {
            // We offered without pad: an answer that claims one is not an answer to our offer.
            guard accept.padRef == nil, accept.padTag == nil else { return false }
            if established, !isPadSeeded { return false }
        }
        // X25519 first: it throws on a low-order point, and then the ML-KEM private key must
        // not have touched the ciphertext that came with it. Otherwise one key could be made
        // to decapsulate any number of chosen ciphertexts, each paired with such a point (the
        // pending offer survives a refused accept).
        let dh = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: p.dhSeed)
        let dhShared = try Primitives.x25519(privateKey: dh, publicKey: accept.dhPublicKey)
        let kemSecret = try PQKEM.decapsulate(seed: p.kemSeed, ciphertext: accept.kemCiphertext)
        let offer = PQOffer(offerID: p.offerID, baseEpoch: p.baseEpoch, timestamp: 0, kemPublicKey: p.kemPublicKey,
                            dhPublicKey: dh.publicKey.rawRepresentation)
        let newRoot: Data
        if let mask, let ref = p.padRef {
            let transcript = Self.padTranscript(offer: offer, accept: accept, a: localID, b: peerID, padRef: ref)
            guard let mixed = Self.padRatchet(root: root, kemSecret: kemSecret, dhSecret: dhShared,
                                              transcript: transcript, mask: mask) else { return false }
            newRoot = mixed
        } else {
            let transcript = Self.transcript(offer: offer, accept: accept, a: localID, b: peerID)
            newRoot = Self.ratchet(root: root, kemSecret: kemSecret, dhSecret: dhShared, transcript: transcript)
        }
        advance(to: newRoot, channelID: channelID, confirmed: true, now: now)
        if mask != nil { padEpoch = epoch }
        unconfirmedBase = nil
        unconfirmedPadEpoch = nil
        pending = nil   // the KEM and X25519 private keys go with it
        return true
    }

    /// Callers have checked `epoch < UInt16.max`: epochs never wrap.
    private mutating func advance(to newRoot: Data, channelID: ChannelID, confirmed: Bool, now: Date) {
        let next = epoch + 1
        for i in epochs.indices where epochs[i].retired == nil { epochs[i].retired = now }
        epochs.append(EpochKeys.derive(root: newRoot, epoch: next, channelID: channelID))
        root = newRoot   // the old root is gone: the chain can't be walked back
        epoch = next
        epochStarted = now
        if confirmed { sendEpoch = next }
        expire(now: now)
    }

    // MARK: Derivation (PROTOCOL.md §5.3)

    static func dhPublic(_ seed: Data) throws -> Data {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation
    }

    /// Binds the new root to both identities and every public value exchanged.
    static func transcript(offer: PQOffer, accept: PQAccept, a: IdentityID, b: IdentityID) -> Data {
        let (lo, hi) = a < b ? (a, b) : (b, a)
        return Primitives.sha384(Primitives.v2("transcript"), lo.bytes, hi.bytes, offer.offerID.bytes,
                                 Data.be(offer.baseEpoch), offer.kemPublicKey, offer.dhPublicKey,
                                 accept.kemCiphertext, accept.dhPublicKey)
    }

    /// root' = HKDF-SHA-384(ikm = ML-KEM secret ‖ X25519 secret, salt = root, info = label ‖ transcript)
    static func ratchet(root: Data, kemSecret: Data, dhSecret: Data, transcript: Data) -> Data {
        Primitives.hkdf(ikm: kemSecret + dhSecret, salt: root, info: Primitives.v2("ratchet") + transcript)
    }

    /// Padlink's transcript (PADLINK.md §7.1 step 4): protocol 2's fields under their own
    /// label, and the pad reference, so both sides agree on which cell was mixed.
    static func padTranscript(offer: PQOffer, accept: PQAccept, a: IdentityID, b: IdentityID, padRef: PadRef) -> Data {
        let (lo, hi) = a < b ? (a, b) : (b, a)
        return Primitives.sha384(Primitives.v2("pad-transcript"), lo.bytes, hi.bytes, offer.offerID.bytes,
                                 Data.be(offer.baseEpoch), offer.kemPublicKey, offer.dhPublicKey,
                                 accept.kemCiphertext, accept.dhPublicKey, padRef.encoded)
    }

    /// root' = HKDF-SHA-384(ikm = ML-KEM secret ‖ X25519 secret, salt = root, info = label ‖ transcript') XOR mask
    ///
    /// The mask is 32 pad bytes used for this and nothing else: a pre-shared key, mixed in the
    /// one way that cannot make the root weaker than protocol 2's, whatever the pad is worth.
    /// Whoever knows the HKDF output (having broken both key exchanges) still lacks the mask.
    /// Nil unless the mask is exactly as long as the root.
    static func padRatchet(root: Data, kemSecret: Data, dhSecret: Data, transcript: Data, mask: Data) -> Data? {
        let unmasked = ratchet(root: root, kemSecret: kemSecret, dhSecret: dhSecret, transcript: transcript)
        guard mask.count == unmasked.count else { return nil }
        return Data(zip(unmasked, mask).map { $0 ^ $1 })
    }

    /// Test hook: a session at a given root.
    static func testing(root: Data, epoch: UInt16, channelID: ChannelID, now: Date = Date()) -> PairSession {
        PairSession(epoch: epoch, root: root, epochStarted: now,
                    epochs: [EpochKeys.derive(root: root, epoch: epoch, channelID: channelID)],
                    pending: nil, lastAccept: nil, unconfirmedBase: nil, sendEpoch: epoch, heardEpoch: nil)
    }
}
