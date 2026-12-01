import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The optical exchange of a one-time pad (PADLINK.md §5): what two phones show each other,
/// screen to camera, right after the pairing handshake, to make pad blocks together.
///
/// The pad is made in rounds. In round `c` each phone shows its own 384-byte contribution to
/// block `c` in 16 DATA frames and, every fifth frame, a STATUS frame saying which of the other's
/// chunks it holds. A phone that holds all 16 and has its own contribution stores
/// `block c = low phone's contribution XOR high phone's contribution` and only then shows the
/// block's digest `D(c)`. A phone may **send** with block `c` only after it has read the other
/// phone's digest of a stored block equal to its own: then both hold the same bytes, and the
/// other copy was on disk when its digest was shown.
///
/// This type is the rules and nothing else. It has no clock (the caller passes `now`), no
/// randomness (the caller's closure supplies contributions), no storage (it emits `.store` and
/// is told the outcome with `stored(index:ok:)`) and no screen. `now` is seconds on one
/// monotonic clock, the same for every call: a call that carries a time before the last frame
/// read is taken for liveness lost, and abandons the round. The app drives it:
///
///     every 0.25 s:        show(exchange.nextFrame(now:contribution:))
///     every code read:     for event in exchange.receive(frame, now:) { … }
///     screen captured, screenshot, app not active, view gone:   exchange.taint(now:)
///
/// **Liveness.** A phone is live while it has read a pad frame from the peer within the last
/// second. DATA frames and non-zero digests are produced only while live; otherwise the only
/// frame is a STATUS with zero digests. So no pad byte is ever shown to a phone that has not
/// shown a pad frame itself, or to a room after the phones part.
///
/// **Secrets.** Our contribution lives here for the round in progress only; the peer's chunks
/// until the block is computed; a block only for the moment it takes to hand it over in
/// `.store`. All of it is zeroed when a round is finished or abandoned. Nothing of it is
/// encoded, printed or reflected. The exchange object itself must never be put into anything
/// that is written to the app's state, sent to the Apple Watch or logged (§6.4).
public struct OrbitPadExchange: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A contribution, and a block: 16 chunks of 24 bytes.
    public static let chunkLength = 24, chunkCount = 16, blockLength = 384
    public static let digestLength = 8
    /// The STATUS version this build writes and reads. Any other is ignored.
    public static let version: UInt8 = 1
    /// How long after the peer's last pad frame a phone still counts as live.
    public static let liveSeconds: TimeInterval = 1.0
    /// DATA frames between two STATUS frames.
    public static let dataPerStatus = 4
    /// The exchange ends when its round reaches this: no block has this index.
    public static let lastRound: UInt16 = 0xFFFF

    /// What the app must do. Events are returned in the order they have to be carried out.
    public enum Event {
        /// Write block `index` to the pad file (on the queue that owns the pad, atomically,
        /// flushed, result checked), then call `stored(index:ok:)`. Emitted once per index at
        /// most. The block's digest is shown to the peer only after `ok == true`.
        case store(index: UInt16, block: Data)
        /// The peer showed a digest of its stored block `index` equal to ours: this phone may
        /// now send with its half of it (§5.3). One light tick (§5.4).
        case sendUsable(index: UInt16)
        /// The peer showed a different digest for block `index`: this phone never sends with it.
        case dead(index: UInt16)
        /// The peer holds no block below `floor`: delete ours below it (§5.2 rule 6).
        case dropBelow(floor: UInt16)
    }

    /// Numbers for the pairing screen. Nothing here is secret.
    public struct Progress: Equatable, Sendable {
        public var round: UInt16
        /// As of the last call that carried a time.
        public var isLive: Bool
        /// How many of the peer's 16 chunks of this round we hold.
        public var chunksHeld: Int
        /// How many of our 16 the peer said it holds (0 until it says so).
        public var chunksDelivered: Int
        /// The last slot wanted a contribution and the pool had none.
        public var waitingForEntropy: Bool
        /// Blocks this exchange stored, and what became of them.
        public var stored: Int, sendUsable: Int, dead: Int
        public var isEnded: Bool
    }

    /// Whether this phone's identity ID sorts below the peer's.
    public let localIsLow: Bool
    /// The round in progress: `c`. It only grows.
    public private(set) var round: UInt16
    /// A pad frame from the peer has been read at least once. Until then the app alternates our
    /// STATUS with the handshake ACK (§5.1); from then on a card frame from the peer means it
    /// started over (§5.2 rule 8, `OrbitHandshake.isCardFrame`).
    public private(set) var peerSeen = false

    private let cardLow: Data, cardHigh: Data

    /// Our contribution to round `c`, once the pool gave one.
    private var mine: [UInt8]?
    /// The peer's chunks of round `c`, and which of them are held (bit i = chunk i).
    private var theirs = [UInt8](repeating: 0, count: OrbitPadExchange.blockLength)
    private var have: UInt16 = 0
    /// The peer's last `have` for round `c`; nil if none was read since `c` changed.
    private var peerHave: UInt16?
    /// The chunk shown last, so the next one needed follows it.
    private var cursor = OrbitPadExchange.chunkCount - 1
    private var dataSinceStatus = 0
    private var waiting = false

    /// When the peer's last pad frame was read; nil while not live.
    private var lastPeerFrame: TimeInterval?

    /// What became of a block this exchange computed.
    private enum Fate {
        /// Handed to the app; the write has not been confirmed. Its digest is not shown.
        case writing
        /// On disk. Its digest is shown; the peer's has not been read.
        case stored
        /// The peer's digest was equal: send-usable.
        case usable
        /// The peer's digest was different: never send-usable.
        case dead
        /// Its round was abandoned (taint): never send-usable here, and its digest is never
        /// shown again.
        case void
    }
    private struct Held {
        let index: UInt16
        var digest: [UInt8]
        var fate: Fate
    }
    /// Blocks of round `c` and `c − 1` only: a STATUS speaks of no other.
    private var held: [Held] = []
    /// Indexes handed out in `.store` whose outcome we have not been told.
    private var writing: [UInt16] = []
    /// The highest index ever handed out in `.store`: an index is never handed out twice.
    private var lastStoreIndex: UInt16?
    /// The lowest and highest index this phone holds for the contact, as far as the exchange
    /// can know; nil if none.
    private var lowest: UInt16?, highest: UInt16?
    /// The highest floor the peer has shown: nothing below it counts as held.
    private var peerFloor: UInt16 = 0
    private var counts = (stored: 0, usable: 0, dead: 0)

    /// - Parameters:
    ///   - localIsLow: whether our identity ID sorts below the peer's (`OrbitHandshake.localIsLow`).
    ///   - cardLow, cardHigh: the two contact cards exactly as exchanged in this handshake
    ///     (`OrbitHandshake.cardLow`, `.cardHigh`).
    ///   - startRound: the smallest even number above the highest block index the pad store has
    ///     held for this contact, 0 if none (§5.2 rule 1), 0xFFFF if the index space is used up.
    ///     An odd value is raised to the next even one, so every exchange begins with a link block.
    ///   - floor: the lowest block index the pad store holds for this contact. Any value at or
    ///     above `startRound` means it holds none.
    ///
    /// Both numbers must count every block an earlier exchange object handed over in `.store`,
    /// written yet or not: read them after the store's queue has drained. An exchange knows
    /// nothing of blocks stored before it was made; it neither shows nor confirms their digests.
    public init(localIsLow: Bool, cardLow: Data, cardHigh: Data, startRound: UInt16, floor: UInt16) {
        self.localIsLow = localIsLow
        self.cardLow = Data(cardLow)
        self.cardHigh = Data(cardHigh)
        round = startRound % 2 == 0 || startRound == Self.lastRound ? startRound : startRound + 1
        if floor < startRound {
            lowest = floor
            highest = startRound - 1
        }
    }

    /// The session byte of our pad frames, and of the peer's. A frame carrying our own is our
    /// reflection in the other phone's glass.
    public var session: UInt8 { localIsLow ? OrbitCode.padSessionLow : OrbitCode.padSessionHigh }
    public var peerSession: UInt8 { localIsLow ? OrbitCode.padSessionHigh : OrbitCode.padSessionLow }

    /// No further round will be run: the 16-bit block index is used up.
    public var isEnded: Bool { round == Self.lastRound }

    public var progress: Progress {
        Progress(round: round, isLive: lastPeerFrame != nil, chunksHeld: have.nonzeroBitCount,
                 chunksDelivered: (peerHave ?? 0).nonzeroBitCount, waitingForEntropy: waiting,
                 stored: counts.stored, sendUsable: counts.usable, dead: counts.dead, isEnded: isEnded)
    }

    // MARK: - Showing

    /// The frame to show for the next 0.25 s slot (§5.2 rule 2).
    ///
    /// While live: the DATA chunks of round `c` that the peer's last `have` does not show (all
    /// of them if none was read since `c` changed), one after the other, with a STATUS after
    /// every fourth. With nothing to send, or no contribution yet, STATUS only. While not live:
    /// a STATUS with zero digests, whatever else is true.
    ///
    /// `contribution` is asked for the 384 bytes of our share of a block (`S XOR E`, §4), and
    /// only when a round needs them: never while not live, never again for a round once it has
    /// returned them. Nil, or anything that is not 384 bytes, means the pool is short: this slot
    /// shows a STATUS and the next one asks again.
    public mutating func nextFrame(now: TimeInterval, contribution: () -> Data?) -> OrbitCode.Frame {
        expire(now: now)
        guard lastPeerFrame != nil else {
            dataSinceStatus = 0
            return status(digests: false)
        }
        if mine == nil, !isEnded {
            if let bytes = contribution(), bytes.count == Self.blockLength {
                mine = [UInt8](bytes)
                waiting = false
            } else {
                waiting = true
            }
        }
        let needed = ~(peerHave ?? 0)
        guard let mine, needed != 0, dataSinceStatus < Self.dataPerStatus else {
            dataSinceStatus = 0
            return status(digests: true)
        }
        dataSinceStatus += 1
        for step in 1 ... Self.chunkCount {
            let i = (cursor + step) % Self.chunkCount
            if needed & (1 << UInt16(i)) != 0 {
                cursor = i
                break
            }
        }
        let chunk = Array(mine[cursor * Self.chunkLength ..< (cursor + 1) * Self.chunkLength])
        return Self.frame(.data(round: round, index: cursor, chunk: chunk), session: session)
    }

    private func status(digests: Bool) -> OrbitCode.Frame {
        var status = Status(round: round, have: have, floor: min(lowest ?? round, writing.min() ?? round, round))
        if digests {
            for block in held where block.fate == .stored || block.fate == .usable || block.fate == .dead {
                if block.index == round {
                    status.digest = block.digest
                } else if UInt32(block.index) + 1 == UInt32(round) {
                    status.previousDigest = block.digest
                }
            }
        }
        return Self.frame(.status(status), session: session)
    }

    // MARK: - Reading

    /// Feeds one decoded code (§5.2 rules 3 to 7). Anything that is not a well-formed pad frame
    /// carrying the peer's session byte changes nothing: a handshake frame, our own reflection,
    /// a STATUS of another version or with non-zero padding.
    public mutating func receive(_ frame: OrbitCode.Frame, now: TimeInterval) -> [Event] {
        expire(now: now)
        guard frame.session == peerSession, let message = Self.parse(frame) else { return [] }
        lastPeerFrame = now
        peerSeen = true
        var events: [Event] = []
        switch message {
        case .data(let q, let index, let chunk):
            // Rule 3: a DATA frame for a round below ours is ignored; a higher round moves us.
            guard q >= round else { return [] }
            if q > round { leaveRound(for: q, void: false) }
            keep(chunk, at: index)
        case .status(let status):
            if status.round > round { leaveRound(for: status.round, void: false) }
            apply(status, to: &events)
        }
        complete(&events)
        return events
    }

    /// Rule 4: keep the chunk if the slot is empty. A different chunk for a filled slot is
    /// ignored if block `c` is stored (or being stored); otherwise the peer started the round
    /// again with a new contribution: forget what we held of the old one and keep this chunk.
    private mutating func keep(_ chunk: [UInt8], at index: Int) {
        guard !isEnded, chunk.count == Self.chunkLength, (0 ..< Self.chunkCount).contains(index),
              !held.contains(where: { $0.index == round }) else { return }
        let bit = UInt16(1) << UInt16(index), range = index * Self.chunkLength ..< (index + 1) * Self.chunkLength
        if have & bit != 0 {
            guard !Self.same(Array(theirs[range]), chunk) else { return }
            Self.wipe(&theirs)
            have = 0
        }
        theirs.replaceSubrange(range, with: chunk)
        have |= bit
    }

    /// Rule 6, then rule 7.
    private mutating func apply(_ status: Status, to events: inout [Event]) {
        // Blocks below the peer's floor are gone from the peer: nothing sealed with them could
        // be opened. The app deletes them; here they stop counting as held.
        peerFloor = max(peerFloor, status.floor)
        // (A block still being written counts: the app's delete is queued behind its write.)
        if let low = [lowest, writing.min()].compactMap({ $0 }).min(), low < status.floor {
            events.append(.dropBelow(floor: status.floor))
            if let top = highest, top >= status.floor {
                lowest = status.floor      // a lower bound: what is left is at or above it
            } else {
                lowest = nil
                highest = nil
            }
        }
        held.removeAll { $0.index < status.floor && $0.fate != .writing }

        // For r in {q, q − 1}: a block we hold, and a digest the peer shows for it.
        var named: [(UInt16, [UInt8])] = [(status.round, status.digest)]
        if status.round > 0 { named.append((status.round - 1, status.previousDigest)) }
        for (r, digest) in named where digest.contains(where: { $0 != 0 }) {
            guard let i = held.firstIndex(where: { $0.index == r }), held[i].fate == .stored else { continue }
            if Self.same(digest, held[i].digest) {
                held[i].fate = .usable
                counts.usable += 1
                events.append(.sendUsable(index: r))
            } else {
                held[i].fate = .dead
                counts.dead += 1
                events.append(.dead(index: r))
            }
        }

        guard status.round == round else { return }
        peerHave = status.have
        // Rule 7: block c is stored and the peer has shown a non-zero D(c), equal or not.
        if !isEnded, status.digest.contains(where: { $0 != 0 }),
           held.contains(where: { $0.index == round && ($0.fate == .usable || $0.fate == .dead) }) {
            leaveRound(for: round + 1, void: false)
        }
    }

    /// Rule 5: with all 16 of the peer's chunks and our own contribution, compute the block and
    /// hand it over to be stored. Never for an index handed over before, and never when the two
    /// contributions are equal: that is our own contribution come back to us (the block would be
    /// all zero), and the round is abandoned.
    private mutating func complete(_ events: inout [Event]) {
        guard !isEnded, have == UInt16.max, let mine, !held.contains(where: { $0.index == round }),
              lastStoreIndex.map({ round > $0 }) ?? true else { return }
        guard !Self.same(mine, theirs) else {
            leaveRound(for: round + 1, void: true)
            return
        }
        var bytes = zip(mine, theirs).map { $0 ^ $1 }
        let block = Data(bytes)
        Self.wipe(&bytes)
        guard let digest = Self.blockDigest(cardLow: cardLow, cardHigh: cardHigh, round: round, block: block) else { return }
        held.append(Held(index: round, digest: [UInt8](digest), fate: .writing))
        writing.append(round)
        lastStoreIndex = round
        // The peer's chunks have done their work; `have` keeps saying we hold them.
        Self.wipe(&theirs)
        events.append(.store(index: round, block: block))
    }

    /// The outcome of the write asked for by `.store`. Only after `ok == true` is the block's
    /// digest shown. If the write failed nothing was stored and nothing derived from the block
    /// leaves the phone: its round is left unfinished and, if it is still the round in progress,
    /// abandoned for the next one (the index is never tried again). A call for an index that is
    /// not waiting for its outcome changes nothing.
    public mutating func stored(index: UInt16, ok: Bool) {
        guard let waitingAt = writing.firstIndex(of: index) else { return }
        writing.remove(at: waitingAt)
        let at = held.firstIndex { $0.index == index }
        if ok, index >= peerFloor {
            lowest = min(lowest ?? index, index)
            highest = max(highest ?? index, index)
            counts.stored += 1
            if let at, held[at].fate == .writing { held[at].fate = .stored }
        } else {
            if let at { held.remove(at: at) }
            if !ok, index == round, !isEnded { leaveRound(for: round + 1, void: true) }
        }
    }

    // MARK: - Liveness and taint

    /// Whether a pad frame from the peer was read within the last second.
    public func isLive(at now: TimeInterval) -> Bool {
        guard let last = lastPeerFrame else { return false }
        return now >= last && now - last <= Self.liveSeconds
    }

    /// §5.1 Taint: the screen became captured or mirrored, a screenshot was taken, the app
    /// stopped being active or the view went away. The round in progress is abandoned (`c`
    /// becomes `c + 1`; its chunks are discarded; a block it already stored stays on disk but
    /// never becomes send-usable here), and nothing is shown but the zero-digest STATUS until a
    /// pad frame from the peer is read again. Blocks of earlier rounds stay valid.
    ///
    /// A taint is a moment, not a state. While its cause lasts (the screen is still being
    /// recorded), keep the exchange from becoming live: do not feed it frames.
    ///
    /// The exchange applies the same to itself when liveness is lost.
    public mutating func taint(now: TimeInterval) {
        lastPeerFrame = nil
        peerHave = nil
        dataSinceStatus = 0
        // A round is in progress once anything of it exists. With nothing drawn, read or
        // stored there is nothing to abandon, and a second taint does not burn another index.
        let inProgress = mine != nil || have != 0 || held.contains { $0.index == round }
        if inProgress, !isEnded { leaveRound(for: round + 1, void: true) }
    }

    private mutating func expire(now: TimeInterval) {
        if lastPeerFrame != nil, !isLive(at: now) { taint(now: now) }
    }

    /// Leaves round `c` for a higher one: by rule 7 (finished), rule 3 (the peer is ahead) or
    /// because it was abandoned (`void`). Either way our contribution and the peer's chunks are
    /// overwritten with zeros; only digests of the two rounds a STATUS can speak of are kept.
    private mutating func leaveRound(for next: UInt16, void: Bool) {
        guard next > round else { return }
        if var gone = mine {
            mine = nil            // first, so that `gone` is the only owner and is zeroed in place
            Self.wipe(&gone)
        }
        Self.wipe(&theirs)
        have = 0
        peerHave = nil
        waiting = false
        cursor = Self.chunkCount - 1
        if void, let i = held.firstIndex(where: { $0.index == round }) {
            held[i].fate = .void
            Self.wipe(&held[i].digest)
        }
        round = next
        held.removeAll { UInt32($0.index) + 1 < UInt32(next) }
    }

    // MARK: - The block digest

    /// `D(r) = SHA-256("NXTPTT pad block" ‖ card_low ‖ card_high ‖ r (u16) ‖ block r)[0 ..< 8]`,
    /// an all-zero result replaced by `00 00 00 00 00 00 00 01` because zero means "no digest"
    /// on the wire (§5.1). Nil unless `block` is 384 bytes. No claim rests on the hash: it only
    /// tells two phones that they stored the same bytes.
    public static func blockDigest(cardLow: Data, cardHigh: Data, round: UInt16, block: Data) -> Data? {
        guard block.count == blockLength else { return nil }
        var hasher = SHA256()
        hasher.update(data: Data("NXTPTT pad block".utf8))
        hasher.update(data: cardLow)
        hasher.update(data: cardHigh)
        hasher.update(data: Data.be(round))
        hasher.update(data: block)
        return nonZero(Data(hasher.finalize().prefix(digestLength)))
    }

    /// A digest as it is shown: an all-zero one becomes `00 00 00 00 00 00 00 01`.
    static func nonZero(_ digest: Data) -> Data {
        digest.contains { $0 != 0 } ? digest : Data([0, 0, 0, 0, 0, 0, 0, 1])
    }

    // MARK: - Frames (§5.1)

    /// STATUS: `round c (u16) ‖ have (u16) ‖ D(c) (8) ‖ D(c−1) (8) ‖ floor (u16) ‖ version (u8) ‖
    /// zeros`, big-endian.
    struct Status: Equatable {
        var round: UInt16
        /// Bit i (value `1 << i`): the sender holds the peer's DATA chunk i of `round`.
        var have: UInt16
        var digest = [UInt8](repeating: 0, count: OrbitPadExchange.digestLength)
        var previousDigest = [UInt8](repeating: 0, count: OrbitPadExchange.digestLength)
        /// The lowest block index the sender holds; its own round if none.
        var floor: UInt16
    }

    enum Message: Equatable {
        /// DATA (`index` 0…15): `round (u16) ‖ 24 bytes`, chunk `index` of a contribution.
        case data(round: UInt16, index: Int, chunk: [UInt8])
        /// STATUS (`index` 16).
        case status(Status)
    }

    static func frame(_ message: Message, session: UInt8) -> OrbitCode.Frame {
        switch message {
        case .data(let round, let index, let chunk):
            return OrbitCode.Frame(kind: 0, index: index, total: OrbitCode.padTotal, session: session,
                                   payload: [UInt8(round >> 8), UInt8(round & 0xFF)] + chunk.prefix(chunkLength))
        case .status(let s):
            var payload: [UInt8] = [UInt8(s.round >> 8), UInt8(s.round & 0xFF), UInt8(s.have >> 8), UInt8(s.have & 0xFF)]
            payload += s.digest.prefix(digestLength) + [UInt8](repeating: 0, count: max(0, digestLength - s.digest.count))
            payload += s.previousDigest.prefix(digestLength)
                + [UInt8](repeating: 0, count: max(0, digestLength - s.previousDigest.count))
            payload += [UInt8(s.floor >> 8), UInt8(s.floor & 0xFF), version]
            return OrbitCode.Frame(kind: 0, index: OrbitCode.padStatusIndex, total: OrbitCode.padTotal,
                                   session: session, payload: payload)
        }
    }

    /// What a pad frame says, or nil for anything that is not exactly one: every length and
    /// range is checked here, so nothing after this trusts the wire. A STATUS whose version is
    /// not 1 or whose trailing bytes are not zero is refused, and so is one whose floor lies
    /// above its own round, which no sender following §5.1 can produce: acting on it would
    /// delete blocks the peer has not disowned.
    static func parse(_ frame: OrbitCode.Frame) -> Message? {
        let p = frame.payload
        guard frame.isPad, frame.kind == 0, p.count == OrbitCode.payloadBytes,
              (0 ... OrbitCode.padStatusIndex).contains(frame.index) else { return nil }
        let round = UInt16(p[0]) << 8 | UInt16(p[1])
        if frame.index < chunkCount {
            return .data(round: round, index: frame.index, chunk: Array(p[2 ..< 2 + chunkLength]))
        }
        let floor = UInt16(p[20]) << 8 | UInt16(p[21])
        guard p[22] == version, p[23...].allSatisfy({ $0 == 0 }), floor <= round else { return nil }
        return .status(Status(round: round, have: UInt16(p[2]) << 8 | UInt16(p[3]), digest: Array(p[4 ..< 12]),
                              previousDigest: Array(p[12 ..< 20]), floor: floor))
    }

    // MARK: - Inside

    /// Equality that takes the same time whatever the bytes are.
    private static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for i in a.indices { difference |= a[i] ^ b[i] }
        return difference == 0
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
    }

    // MARK: - Nothing secret is printed

    public var description: String {
        "OrbitPadExchange(round: \(round), live: \(lastPeerFrame != nil), held: \(have.nonzeroBitCount)/16)"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["progress": progress], displayStyle: .struct) }
}
