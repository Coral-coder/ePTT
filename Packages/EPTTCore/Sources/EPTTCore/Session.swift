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

    public var encoded: Data {
        var b = unsignedFields
        b.addIfPresent(.signature, signature)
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

    public init(offerID: MessageID, baseEpoch: UInt16, timestamp: UInt64, kemPublicKey: Data, dhPublicKey: Data) {
        self.offerID = offerID
        self.baseEpoch = baseEpoch
        self.timestamp = timestamp
        self.kemPublicKey = kemPublicKey
        self.dhPublicKey = dhPublicKey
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
    }
}

/// PQ_ACCEPT (0x08): completes a rekey.
public struct PQAccept: Equatable {
    public var offerID: MessageID
    public var baseEpoch: UInt16
    public var timestamp: UInt64
    public var kemCiphertext: Data
    public var dhPublicKey: Data

    public var encoded: Data {
        var b = TLVBuilder()
        b.add(.timestamp, integer: timestamp)
        b.add(.ephemeralKey, dhPublicKey)
        b.add(.kemCiphertext, kemCiphertext)
        b.add(.offerID, offerID.bytes)
        b.add(.baseEpoch, integer: baseEpoch)
        return b.encoded
    }

    public init(offerID: MessageID, baseEpoch: UInt16, timestamp: UInt64, kemCiphertext: Data, dhPublicKey: Data) {
        self.offerID = offerID
        self.baseEpoch = baseEpoch
        self.timestamp = timestamp
        self.kemCiphertext = kemCiphertext
        self.dhPublicKey = dhPublicKey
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
    }
}

public enum SessionError: Error, Equatable {
    /// The session is at the last epoch a 16-bit counter can number. It can't be rekeyed again
    /// (epochs never wrap); only a restart from epoch 0 starts a new chain.
    case epochExhausted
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

    /// Call when a packet sealed under `e` arrives from the peer: they hold that epoch.
    public mutating func peerUsed(epoch e: UInt16) {
        if e > sendEpoch, keys(forEpoch: e) != nil {
            sendEpoch = e
            if e == epoch { unconfirmedBase = nil }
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
        if let p = pending, now.timeIntervalSince(p.created) > PairSession.offerLifetime { pending = nil }
    }

    // MARK: Rekey

    /// Starts a rekey (or returns the pending one, to retransmit).
    /// Throws `SessionError.epochExhausted` at the last epoch: there is no epoch to move to.
    public mutating func offer(now: Date = Date()) throws -> PQOffer {
        guard epoch < UInt16.max else { throw SessionError.epochExhausted }
        if let p = pending, p.baseEpoch == epoch {
            return PQOffer(offerID: p.offerID, baseEpoch: p.baseEpoch, timestamp: currentTimestamp(now),
                           kemPublicKey: p.kemPublicKey, dhPublicKey: try Self.dhPublic(p.dhSeed))
        }
        let kem = try PQKEM.generate()
        let dh = Curve25519.KeyAgreement.PrivateKey()
        let p = PendingOffer(offerID: .random(), baseEpoch: epoch, kemSeed: kem.seed, kemPublicKey: kem.publicKey,
                             dhSeed: dh.rawRepresentation, created: now)
        pending = p
        return PQOffer(offerID: p.offerID, baseEpoch: p.baseEpoch, timestamp: currentTimestamp(now),
                       kemPublicKey: p.kemPublicKey, dhPublicKey: dh.publicKey.rawRepresentation)
    }

    public enum OfferResult: Equatable {
        /// Send this accept back (plaintext of a PQ_ACCEPT). The session advanced, unless this
        /// was a repeat of the offer already answered.
        case reply(Data)
        /// Nothing to do (stale, older than the offer we already answered, or we win the
        /// tie-break).
        case ignore
    }

    /// Answers a peer's offer. When both sides offer at once, the offer of the identity that
    /// sorts lower stands and the other is ignored. The session changes only when this returns
    /// a new answer: not on `.ignore`, not on a repeat of the offer already answered, and not
    /// when it throws.
    public mutating func receive(offer: PQOffer, channelID: ChannelID, localID: IdentityID, peerID: IdentityID,
                                 now: Date = Date()) throws -> OfferResult {
        if let sent = lastAccept, sent.offerID == offer.offerID {
            // The same offer again: the same answer (no second encapsulation, no state change),
            // stamped now. A receiver drops messages older than two minutes, and the timestamp
            // is not in the transcript, so only a freshly stamped copy can still complete.
            return .reply(Self.restamped(sent.plaintext, now: now))
        }
        // Everything else happens on a copy that replaces the session only once there is an
        // answer to send. Stepping back and then failing (a malformed key in the offer) must not
        // leave a session that has dropped an epoch but would still hand out the accept for it.
        var next = self
        let result = try next.answer(offer, channelID: channelID, localID: localID, peerID: peerID, now: now)
        if case .reply = result { self = next }
        return result
    }

    private mutating func answer(_ offer: PQOffer, channelID: ChannelID, localID: IdentityID, peerID: IdentityID,
                                 now: Date) throws -> OfferResult {
        if offer.baseEpoch &+ 1 == epoch, sendEpoch < epoch, let base = unconfirmedBase {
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
            // The undone epoch's number will be used again with other keys.
            if let heard = heardEpoch, heard > epoch { heardEpoch = nil }
        }
        guard offer.baseEpoch == epoch, epoch < UInt16.max else { return .ignore }
        if let p = pending, p.baseEpoch == epoch, localID < peerID { return .ignore }
        let kem = try PQKEM.encapsulate(to: offer.kemPublicKey)
        let dh = Curve25519.KeyAgreement.PrivateKey()
        let dhShared = try Primitives.x25519(privateKey: dh, publicKey: offer.dhPublicKey)
        let accept = PQAccept(offerID: offer.offerID, baseEpoch: offer.baseEpoch, timestamp: currentTimestamp(now),
                              kemCiphertext: kem.ciphertext, dhPublicKey: dh.publicKey.rawRepresentation)
        let transcript = Self.transcript(offer: offer, accept: accept, a: localID, b: peerID)
        let base = root
        advance(to: Self.ratchet(root: root, kemSecret: kem.sharedSecret, dhSecret: dhShared, transcript: transcript),
                channelID: channelID, confirmed: false, now: now)
        unconfirmedBase = base
        pending = nil
        lastAccept = SentAccept(offerID: offer.offerID, plaintext: accept.encoded, answeredAt: now,
                                offerTimestamp: offer.timestamp)
        return .reply(accept.encoded)
    }

    /// A stored accept with the timestamp replaced: same offer ID, base epoch, KEM ciphertext
    /// and X25519 key, so it completes to the same root.
    private static func restamped(_ plaintext: Data, now: Date) -> Data {
        guard var accept = try? PQAccept(decoding: plaintext) else { return plaintext }
        accept.timestamp = currentTimestamp(now)
        return accept.encoded
    }

    /// Completes our own offer. Returns false if it doesn't match (stale or a duplicate).
    @discardableResult
    public mutating func receive(accept: PQAccept, channelID: ChannelID, localID: IdentityID, peerID: IdentityID,
                                 now: Date = Date()) throws -> Bool {
        guard let p = pending, p.offerID == accept.offerID, p.baseEpoch == accept.baseEpoch,
              accept.baseEpoch == epoch, epoch < UInt16.max else { return false }
        // X25519 first: it throws on a low-order point, and then the ML-KEM private key must
        // not have touched the ciphertext that came with it. Otherwise one key could be made
        // to decapsulate any number of chosen ciphertexts, each paired with such a point (the
        // pending offer survives a refused accept).
        let dh = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: p.dhSeed)
        let dhShared = try Primitives.x25519(privateKey: dh, publicKey: accept.dhPublicKey)
        let kemSecret = try PQKEM.decapsulate(seed: p.kemSeed, ciphertext: accept.kemCiphertext)
        let offer = PQOffer(offerID: p.offerID, baseEpoch: p.baseEpoch, timestamp: 0, kemPublicKey: p.kemPublicKey,
                            dhPublicKey: dh.publicKey.rawRepresentation)
        let transcript = Self.transcript(offer: offer, accept: accept, a: localID, b: peerID)
        advance(to: Self.ratchet(root: root, kemSecret: kemSecret, dhSecret: dhShared, transcript: transcript),
                channelID: channelID, confirmed: true, now: now)
        unconfirmedBase = nil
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

    /// Test hook: a session at a given root.
    static func testing(root: Data, epoch: UInt16, channelID: ChannelID, now: Date = Date()) -> PairSession {
        PairSession(epoch: epoch, root: root, epochStarted: now,
                    epochs: [EpochKeys.derive(root: root, epoch: epoch, channelID: channelID)],
                    pending: nil, lastAccept: nil, unconfirmedBase: nil, sendEpoch: epoch, heardEpoch: nil)
    }
}
