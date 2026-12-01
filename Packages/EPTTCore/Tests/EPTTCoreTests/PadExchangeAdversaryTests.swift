import XCTest
@testable import EPTTCore

/// A second, independent two-phone simulator for the optical pad exchange (PADLINK.md §5),
/// written for the review of `OrbitPadExchange`. It shares no code with
/// `OrbitPadSimulationTests`, and differs from it in three ways:
///
/// - Each phone's pad file is a real `PadBook`, driven the way the app has to drive it: block
///   writes on a queue that may be slow or fail, the start round and the floor of a new exchange
///   read from the book, deletes queued behind writes. At the end every send-usable cell is
///   actually used: a text sealed by one book must open in the other, a link cell reserved in
///   one must be found, byte for byte, in the other.
/// - Disturbances are placed at *every* tick of a short run, not drawn at random: one phone
///   making a new exchange object, a taint, a failed write, a gap in what one camera reads.
///   Each run then ends with a stretch of perfect channel in which a block must complete.
/// - The harness keeps its own account of what each phone may show (when it last read a real
///   frame from the peer, which contribution it drew for which round, which rounds it had to
///   abandon) and never asks the exchange.
///
/// Checked in every run:
///
/// (a) a phone told `.sendUsable(r)` holds block r and the other phone's pad file holds the
///     same bytes; and at the end, whatever one book will send with, the other opens;
/// (b) no index is written twice, and `.store` never names an index the pad file ever held;
///     a stored block is this phone's contribution XOR chunks the peer drew for that round;
/// (c) while a phone is not live (no real pad frame from the peer in the last second, or none
///     since a taint) it shows only a STATUS with zero digests and draws no contribution; a
///     DATA frame is a chunk of the contribution drawn for the round in progress; a digest is
///     shown only for a block already on disk;
/// (d) a round a phone abandoned (taint, or liveness lost) never becomes send-usable on it, its
///     digest is never shown again, and with frames read as they are shown it does not become
///     send-usable on the other phone afterwards either;
/// (e) once the channel is perfect and nothing disturbs the phones, a block becomes
///     send-usable on both: no deadlock;
/// (f) an exchange object's round never goes backward, and every frame it shows names it;
/// (g) a floor deletes only blocks the phone that showed it does not hold, and a phone's floor
///     is never above a block it holds or is writing;
/// (h) a phone that has handed a round's block over goes on saying it holds all 16 of the
///     peer's chunks of that round: it asks for nothing it has already used.
final class PadExchangeAdversaryTests: XCTestCase {
    typealias Exchange = OrbitPadExchange

    static let cardLow = Data("review: the low phone's card".utf8)
    static let cardHigh = Data("review: the high phone's card".utf8)
    static let zero8 = [UInt8](repeating: 0, count: 8)
    static let lowID = try! IdentityID(bytes: Data(repeating: 0x11, count: 16))
    static let highID = try! IdentityID(bytes: Data(repeating: 0xEE, count: 16))

    /// xorshift64*: the harness's only randomness, so every run can be repeated from its plan.
    struct Dice {
        var s: UInt64
        init(_ seed: UInt64) { s = (seed &+ 1) &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next() -> UInt64 {
            s ^= s >> 12
            s ^= s << 25
            s ^= s >> 27
            return s &* 0x2545_F491_4F6C_DD1D
        }
        /// Certain outcomes use no randomness, so a perfect channel is the same for every seed.
        mutating func chance(_ p: Double) -> Bool {
            if p >= 1 { return true }
            if p <= 0 { return false }
            return Double(next() >> 11) * 0x1p-53 < p
        }
        mutating func bytes(_ count: Int) -> Data {
            var out = [UInt8]()
            out.reserveCapacity(count + 8)
            while out.count < count {
                var word = next()
                for _ in 0 ..< 8 {
                    out.append(UInt8(truncatingIfNeeded: word))
                    word >>= 8
                }
            }
            return Data(out.prefix(count))
        }
    }

    /// One phone: the pad file, the app's write queue, the exchange object of the moment, and
    /// the harness's own ledger.
    struct Phone {
        let name: String
        let low: Bool
        /// The pad file. It outlives every exchange object.
        var book: PadBook
        /// The same blocks, where the harness can read them.
        var disk: [UInt16: Data] = [:]
        var x: Exchange?

        /// Writes the app has queued, in order, and the tick each lands at.
        var queue: [(due: Int, index: UInt16, block: Data)] = []
        /// The highest floor the peer has shown this exchange object: a delete queued behind a
        /// write removes the block again when it lands.
        var dropFloor: UInt16 = 0
        var writeDelay = 0
        var writes = 0
        var failing: Set<Int> = []
        var entropy = true

        // The ledger. `drawn`, `tainted` and `handed` are about the exchange object of the moment.
        var lastGenuine: Double?
        var drawn: [UInt16: Data] = [:]
        var tainted: [UInt16: Int] = [:]
        var handed: Set<UInt16> = []
        /// Every contribution any of this phone's exchange objects drew for a round.
        var everDrawn: [UInt16: [Data]] = [:]
        var everWritten: [UInt16: Data] = [:]
        var usable: Set<UInt16> = []
        var dead: Set<UInt16> = []
        var recent: [OrbitCode.Frame] = []

        var session: UInt8 { low ? OrbitCode.padSessionLow : OrbitCode.padSessionHigh }
    }

    /// What happens to the two phones. Ticks are 0.25 s. After `ticks` comes `calm`: a perfect
    /// channel, entropy, no failures and nobody touching anything.
    struct Plan {
        var name = "clean"
        var seed: UInt64 = 1
        var ticks = 60
        var calm = 110
        /// Block indexes each pad file holds from an earlier pairing (the same bytes where both
        /// hold an index; send-usable on both where both hold it).
        var before: (a: [UInt16], b: [UInt16]) = ([], [])
        var enterB = 0
        /// The chance that B reads a frame A shows, and that A reads one B shows.
        var p = (ab: 1.0, ba: 1.0)
        /// Tick → the phones (0 = A, the low one; 1 = B) that get a new exchange object there.
        var restarts: [Int: [Int]] = [:]
        var taints: [Int: [Int]] = [:]
        /// A taint whose cause lasts: the phone is tainted at every tick of the range and is fed
        /// nothing meanwhile.
        var held: [(who: Int, ticks: Range<Int>)] = []
        /// Ticks during which a phone's camera reads nothing.
        var deaf: [(who: Int, ticks: Range<Int>)] = []
        /// Ticks during which a phone does nothing at all: its timer does not fire and its
        /// camera delivers nothing (the app hitched). Its screen keeps the last frame, which
        /// the other phone goes on reading. With `staggered`, B then reads a frame before it
        /// next shows one, so it is `receive` that finds liveness lost.
        var frozen: [(who: Int, ticks: Range<Int>)] = []
        var stalls: [(who: Int, ticks: Range<Int>)] = []
        /// Which of a phone's writes fail, counted from 0.
        var failing: (a: Set<Int>, b: Set<Int>) = ([], [])
        var writeDelay = (a: 0, b: 0)
        /// A frame read one tick after it was shown, or read twice.
        var late = 0.0, duplicate = 0.0
        /// Per tick, during the first `ticks`.
        var randomTaint = 0.0, randomRestart = 0.0, randomWriteFailure = 0.0
        /// Feed both phones what they must ignore, every tick.
        var junk = false
        /// B's slot begins after it has read what A shows in the same tick, instead of both
        /// phones showing at the same instant: the other way two unsynchronised timers can fall.
        var staggered = false
        /// Slots that do not fall on a grid of 0.25 s: each tick comes up to 0.19 s late.
        var jitter = false
        /// Ticks during which both phones draw the very same bytes for a round (two pools in
        /// the same state): such a block would be all zero and must never be handed over.
        var twins: Range<Int>?
    }

    struct Outcome {
        var violations: [String] = []
        var bothUsable = 0
        var bothUsableInCalm = 0
        var storedBlocks = 0
        var deadBlocks = 0
        var taints = 0
        var floorDeletions = 0
        var texts = 0, linkCells = 0
        var fingerprint: UInt64 = 0xCBF2_9CE4_8422_2325
        var trace: [String] = []
    }

    struct World {
        var plan: Plan
        var phones: [Phone]
        var dice: Dice
        /// Contributions come from their own generator, so two runs that behave alike draw alike.
        var contributions: Dice
        var junkDice: Dice
        var out = Outcome()
        var tick = 0
        var now = 0.0
        var tracing: Bool
        var lateBox: [(to: Int, frame: OrbitCode.Frame)] = []
        /// What is on each screen: a phone that hitches goes on showing it.
        var onScreen: [OrbitCode.Frame?] = [nil, nil]
        var usableAt: [[UInt16: Int]] = [[:], [:]]

        init(_ plan: Plan, tracing: Bool = false) {
            self.plan = plan
            self.tracing = tracing
            dice = Dice(plan.seed)
            contributions = Dice(plan.seed ^ 0xC0FF_EE00)
            junkDice = Dice(plan.seed ^ 0x0BAD_F00D)
            phones = [Phone(name: "A", low: true, book: PadBook(localIsLow: true, marker: Data("m".utf8))),
                      Phone(name: "B", low: false, book: PadBook(localIsLow: false, marker: Data("m".utf8)))]
            var old = Dice(plan.seed ^ 0x01D_B10C)
            let all = Set(plan.before.a).union(plan.before.b).sorted()
            for index in all {
                let block = old.bytes(384)
                for who in 0 ... 1 where (who == 0 ? plan.before.a : plan.before.b).contains(index) {
                    precondition(phones[who].book.store(block: index, bytes: block))
                    phones[who].disk[index] = block
                    phones[who].everWritten[index] = block
                }
                if plan.before.a.contains(index), plan.before.b.contains(index) {
                    for who in 0 ... 1 {
                        precondition(phones[who].book.markSendUsable(index))
                        phones[who].usable.insert(index)
                    }
                }
            }
            phones[0].writeDelay = plan.writeDelay.a
            phones[1].writeDelay = plan.writeDelay.b
            phones[0].failing = plan.failing.a
            phones[1].failing = plan.failing.b
        }

        // MARK: Bookkeeping

        mutating func fail(_ what: String) {
            if out.violations.count < 6 { out.violations.append("t=\(tick): \(what)") }
            if tracing { note("!! \(what)") }
        }

        mutating func note(_ what: String) {
            out.trace.append("t=\(tick) \(what)")
        }

        mutating func hash(_ bytes: [UInt8]) {
            for byte in bytes { out.fingerprint = (out.fingerprint ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        }

        func live(_ who: Int) -> Bool {
            guard let last = phones[who].lastGenuine else { return false }
            return now - last <= 1.0
        }

        static func describe(_ frame: OrbitCode.Frame) -> String {
            switch Exchange.parse(frame) {
            case .data(let round, let index, _)?:
                return "DATA(r\(round), \(index))"
            case .status(let s)?:
                let d = s.digest == PadExchangeAdversaryTests.zero8 ? "-" : "D", e = s.previousDigest == PadExchangeAdversaryTests.zero8 ? "-" : "D"
                return "STATUS(r\(s.round), have \(String(s.have, radix: 16)), \(d)\(e), floor \(s.floor))"
            case nil:
                return "not a pad frame"
            }
        }

        // MARK: What the app does

        /// A new exchange object, as the app makes one: after the writes on its queue have
        /// landed, with the start round and the floor read from the pad file.
        mutating func open(_ who: Int) {
            while !phones[who].queue.isEmpty {
                let write = phones[who].queue.removeFirst()
                land(who, write.index, write.block)
            }
            let start = phones[who].book.nextRound ?? Exchange.lastRound
            phones[who].x = Exchange(localIsLow: phones[who].low, cardLow: PadExchangeAdversaryTests.cardLow, cardHigh: PadExchangeAdversaryTests.cardHigh,
                                     startRound: start, floor: phones[who].book.lowestIndex ?? start)
            phones[who].lastGenuine = nil
            phones[who].drawn = [:]
            phones[who].tainted = [:]
            phones[who].handed = []
            phones[who].dropFloor = 0
            phones[who].recent = []
            onScreen[who] = nil
            if tracing { note("\(phones[who].name) opens an exchange at round \(start)") }
        }

        /// A queued write lands: the pad file takes the block or does not, and the exchange is told.
        mutating func land(_ who: Int, _ index: UInt16, _ block: Data) {
            let ordinal = phones[who].writes
            phones[who].writes += 1
            var ok = !phones[who].failing.contains(ordinal)
            if ok, tick < plan.ticks, dice.chance(plan.randomWriteFailure) { ok = false }
            if ok {
                if let earlier = phones[who].everWritten[index] {
                    fail("(b) \(phones[who].name): index \(index) written again\(earlier == block ? "" : " with other contents")")
                }
                ok = phones[who].book.store(block: index, bytes: block)
                if !ok { fail("(b) \(phones[who].name): the pad file refused block \(index)") }
            }
            if ok {
                phones[who].everWritten[index] = block
                phones[who].disk[index] = block
                out.storedBlocks += 1
                if index < phones[who].dropFloor { delete(who, below: phones[who].dropFloor) }
            }
            if tracing { note("\(phones[who].name) write of block \(index) \(ok ? "landed" : "FAILED")") }
            let before = phones[who].x?.round
            phones[who].x?.stored(index: index, ok: ok)
            if let before, let after = phones[who].x?.round, after < before {
                fail("(f) \(phones[who].name): round went from \(before) to \(after) on stored()")
            }
        }

        /// (g): what a floor deletes, the phone that showed the floor must not hold or be writing.
        mutating func delete(_ who: Int, below floor: UInt16) {
            let peer = 1 - who
            for index in phones[who].disk.keys.sorted() where index < floor {
                if phones[peer].disk[index] != nil || phones[peer].queue.contains(where: { $0.index == index }) {
                    fail("(g) \(phones[who].name) deletes block \(index) below floor \(floor), but \(phones[peer].name) holds it")
                }
                phones[who].disk[index] = nil
                out.floorDeletions += 1
            }
            phones[who].book.dropBlocks(below: floor)
        }

        mutating func handle(_ who: Int, _ events: [Exchange.Event]) {
            let peer = 1 - who, name = phones[who].name
            for event in events {
                switch event {
                case .store(let index, let block):
                    if tracing { note("\(name) .store(\(index))") }
                    hash([1, UInt8(index >> 8), UInt8(index & 0xFF)] + [UInt8](block))
                    if !phones[who].handed.insert(index).inserted { fail("(b) \(name): .store(\(index)) twice from one exchange") }
                    if phones[who].everWritten[index] != nil || (phones[who].book.highestIndex.map { index <= $0 } ?? false) {
                        fail("(b) \(name): .store(\(index)) for an index its pad file already had")
                    }
                    if block.count != 384 {
                        fail("\(name): a block of \(block.count) bytes")
                    } else if !block.contains(where: { $0 != 0 }) {
                        fail("(b) \(name): block \(index) is all zero: its own contribution came back to it")
                    } else if let mine = phones[who].drawn[index] {
                        // What is left after taking our contribution out must be, chunk by chunk,
                        // something the peer drew for this round: never our own bytes come back,
                        // never another round's.
                        let theirs = [UInt8](zip(block, mine).map { $0 ^ $1 })
                        let candidates = (phones[peer].everDrawn[index] ?? []).map { [UInt8]($0) }
                        for i in 0 ..< 16 {
                            let chunk = Array(theirs[i * 24 ..< i * 24 + 24])
                            if !candidates.contains(where: { Array($0[i * 24 ..< i * 24 + 24]) == chunk }) {
                                fail("(b) \(name): block \(index), chunk \(i) is not from the peer's contribution to that round")
                                break
                            }
                        }
                    } else {
                        fail("(b) \(name): .store(\(index)) without a contribution of its own")
                    }
                    if phones[who].writeDelay == 0 {
                        land(who, index, block)
                    } else {
                        phones[who].queue.append((tick + phones[who].writeDelay, index, block))
                    }
                case .sendUsable(let index):
                    if tracing { note("\(name) .sendUsable(\(index))") }
                    hash([2, UInt8(index >> 8), UInt8(index & 0xFF)])
                    if let mine = phones[who].disk[index] {
                        if phones[peer].disk[index] != mine {
                            let how = phones[peer].disk[index] == nil ? "holds none" : "holds other bytes"
                            fail("(a) \(name): send-usable \(index), but \(phones[peer].name) \(how)")
                        }
                    } else {
                        fail("(a) \(name): send-usable \(index) which is not in its own pad file")
                    }
                    if let at = phones[who].tainted[index] { fail("(d) \(name): round \(index), abandoned at t=\(at), became send-usable") }
                    if plan.late == 0, let at = phones[peer].tainted[index] {
                        fail("(d) \(name): send-usable \(index) after \(phones[peer].name) abandoned that round at t=\(at)")
                    }
                    if phones[who].dead.contains(index) { fail("\(name): dead round \(index) became send-usable") }
                    if !phones[who].usable.insert(index).inserted { fail("\(name): send-usable \(index) twice") }
                    if !phones[who].book.markSendUsable(index) { fail("\(name): the pad file would not mark \(index) send-usable") }
                    usableAt[who][index] = tick
                    if let other = usableAt[peer][index] {
                        out.bothUsable += 1
                        if max(tick, other) >= plan.ticks { out.bothUsableInCalm += 1 }
                    }
                case .dead(let index):
                    if tracing { note("\(name) .dead(\(index))") }
                    hash([3, UInt8(index >> 8), UInt8(index & 0xFF)])
                    if phones[who].usable.contains(index) { fail("\(name): send-usable round \(index) became dead") }
                    if let mine = phones[who].disk[index], phones[peer].disk[index] == mine {
                        fail("\(name): round \(index) dead although both hold the same block")
                    }
                    if phones[who].dead.insert(index).inserted { out.deadBlocks += 1 }
                    _ = phones[who].book.markDead(index)
                case .dropBelow(let floor):
                    if tracing { note("\(name) .dropBelow(\(floor))") }
                    hash([4, UInt8(floor >> 8), UInt8(floor & 0xFF)])
                    phones[who].dropFloor = max(phones[who].dropFloor, floor)
                    delete(who, below: floor)
                }
            }
        }

        /// A round the phone was in when it was tainted or lost liveness. If it had drawn a
        /// contribution for it, the round must be over.
        mutating func abandoned(_ who: Int, _ before: UInt16, _ after: UInt16) {
            out.taints += 1
            let drew = phones[who].drawn[before] != nil
            if drew, after == before, before != Exchange.lastRound {
                fail("(d) \(phones[who].name): round \(before) had a contribution shown and was not abandoned")
            }
            if drew || after != before { phones[who].tainted[before] = tick }
            phones[who].lastGenuine = nil
        }

        mutating func taint(_ who: Int) {
            guard phones[who].x != nil else { return }
            let before = phones[who].x!.round
            phones[who].x!.taint(now: now)
            let after = phones[who].x!.round
            if after < before { fail("(f) \(phones[who].name): round went from \(before) to \(after) on taint") }
            if tracing { note("\(phones[who].name) TAINT in round \(before), now \(after)") }
            abandoned(who, before, after)
        }

        // MARK: Showing and reading

        mutating func show(_ who: Int) -> OrbitCode.Frame? {
            guard var x = phones[who].x else { return nil }
            phones[who].x = nil
            let name = phones[who].name, before = x.round
            let wasLive = live(who), lost = !wasLive && phones[who].lastGenuine != nil
            let entropy = phones[who].entropy
            let twin = (plan.twins?.contains(tick) ?? false) && tick < plan.ticks
            var source = twin ? Dice(plan.seed ^ 0x7717_0000 ^ UInt64(before)) : contributions
            var asked = false
            var gave: Data?
            let frame = x.nextFrame(now: now) {
                asked = true
                guard entropy else { return nil }
                gave = source.bytes(384)
                return gave
            }
            if !twin { contributions = source }
            let after = x.round
            phones[who].x = x

            if after < before { fail("(f) \(name): round went from \(before) to \(after) while showing") }
            if lost {
                abandoned(who, before, after)
            } else if after != before {
                fail("\(name): round moved from \(before) to \(after) while showing, with nothing lost")
            }
            if asked, !wasLive { fail("(c) \(name): a contribution was asked for while not live") }
            if let gave {
                if phones[who].drawn[after] != nil { fail("(c) \(name): a second contribution for round \(after)") }
                phones[who].drawn[after] = gave
                phones[who].everDrawn[after, default: []].append(gave)
            }
            if !frame.isPad || frame.session != phones[who].session || frame.kind != 0 { fail("\(name): not a pad frame of its own") }
            hash(frame.bytes)
            switch Exchange.parse(frame) {
            case .data(let round, let index, let chunk)?:
                if !wasLive { fail("(c) \(name): DATA(r\(round), \(index)) while not live") }
                if round != after { fail("(f) \(name): DATA for round \(round) in round \(after)") }
                if phones[who].tainted[round] != nil { fail("(d) \(name): DATA of the abandoned round \(round)") }
                if phones[who].drawn[round].map({ Array([UInt8]($0)[index * 24 ..< index * 24 + 24]) != chunk }) ?? true {
                    fail("(c) \(name): DATA(r\(round), \(index)) is not that chunk of the contribution drawn for the round")
                }
            case .status(let s)?:
                if s.round != after { fail("(f) \(name): STATUS for round \(s.round) in round \(after)") }
                if phones[who].handed.contains(s.round), s.have != 0xFFFF {
                    fail("(h) \(name): block \(s.round) was handed over, yet its STATUS asks for chunks again (have \(String(s.have, radix: 16)))")
                }
                if !wasLive, s.digest != PadExchangeAdversaryTests.zero8 || s.previousDigest != PadExchangeAdversaryTests.zero8 { fail("(c) \(name): a digest while not live") }
                for (r, digest) in [(Int(s.round), s.digest), (Int(s.round) - 1, s.previousDigest)] where digest != PadExchangeAdversaryTests.zero8 {
                    guard r >= 0, let block = phones[who].disk[UInt16(r)] else {
                        fail("(c) \(name): a digest for block \(r), which is not on its disk")
                        continue
                    }
                    if Data(digest) != PadBlockDigest.compute(cardLow: PadExchangeAdversaryTests.cardLow, cardHigh: PadExchangeAdversaryTests.cardHigh, index: UInt16(r), block: block) {
                        fail("\(name): a wrong digest for block \(r)")
                    }
                    if phones[who].tainted[UInt16(r)] != nil { fail("(d) \(name): the digest of abandoned round \(r) shown again") }
                }
                let lowest = (Array(phones[who].disk.keys) + phones[who].queue.map(\.index)).min()
                if let lowest, s.floor > lowest { fail("(g) \(name): floor \(s.floor) above block \(lowest), which it holds or is writing") }
                if s.floor > s.round { fail("(g) \(name): floor \(s.floor) above its round \(s.round)") }
            case nil:
                fail("\(name): showed a frame that does not parse")
            }
            if tracing { note("\(name) shows \(Self.describe(frame))\(wasLive ? "" : " [not live]")") }
            phones[who].recent.append(frame)
            if phones[who].recent.count > 6 { phones[who].recent.removeFirst() }
            return frame
        }

        /// One decoded code reaches a phone. `genuine`: the peer's exchange showed it.
        mutating func feed(_ who: Int, _ frame: OrbitCode.Frame, genuine: Bool) {
            guard phones[who].x != nil else { return }
            let name = phones[who].name, before = phones[who].x!.round, progress = phones[who].x!.progress
            let lost = !live(who) && phones[who].lastGenuine != nil
            let events = phones[who].x!.receive(frame, now: now)
            let after = phones[who].x!.round
            if after < before { fail("(f) \(name): round went from \(before) to \(after) on a frame") }
            if lost { abandoned(who, before, after) }
            if genuine {
                phones[who].lastGenuine = now
                if tracing { note("\(name) reads \(Self.describe(frame))") }
            } else if !events.isEmpty || (!lost && phones[who].x!.progress != progress) {
                fail("\(name): changed by a frame it must ignore (\(frame.kind), \(frame.index), \(frame.total), session \(frame.session))")
            }
            handle(who, events)
        }

        /// Everything a phone has to ignore: its own frames mirrored back, handshake frames
        /// (also under the pad session bytes), and pad-shaped frames that are not well formed.
        mutating func junk(for who: Int) -> [OrbitCode.Frame] {
            let own = phones[who].session, peer = phones[1 - who].session
            var frames = phones[who].recent
            let card = Data((0 ..< 26 * 17).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
            for session in [peer, own, 0x00, 0xFF] {
                let split = OrbitHandshake.split(kind: 0, session: session, message: card)
                frames.append(split[Int(junkDice.next() % 17)])
            }
            frames.append(OrbitCode.Frame(kind: 1, index: 0, total: 1, session: peer, payload: [UInt8](junkDice.bytes(16))))
            let round = phones[who].x?.round ?? 0
            let high = [UInt8(round >> 8), UInt8(round & 0xFF)]
            // STATUS of another version, with a non-zero trailing byte, with a floor above its round.
            var payload = high + [0xFF, 0xFF] + [UInt8](repeating: 0xAB, count: 16) + high + [2]
            frames.append(OrbitCode.Frame(kind: 0, index: 16, total: 200, session: peer, payload: payload))
            payload = high + [0xFF, 0xFF] + [UInt8](repeating: 0xAB, count: 16) + high + [1, 0, 0, 1]
            frames.append(OrbitCode.Frame(kind: 0, index: 16, total: 200, session: peer, payload: payload))
            if round < 0xFFFF {
                let above = round + 1
                payload = high + [0xFF, 0xFF] + [UInt8](repeating: 0xAB, count: 16) + [UInt8(above >> 8), UInt8(above & 0xFF), 1]
                frames.append(OrbitCode.Frame(kind: 0, index: 16, total: 200, session: peer, payload: payload))
            }
            // Pad-marked frames no pad sender makes.
            let chunk = [0xFF, 0xFF] + [UInt8](junkDice.bytes(24))
            frames.append(OrbitCode.Frame(kind: 0, index: 17, total: 200, session: peer, payload: chunk))
            frames.append(OrbitCode.Frame(kind: 0, index: 126, total: 200, session: peer, payload: chunk))
            frames.append(OrbitCode.Frame(kind: 1, index: 3, total: 200, session: peer, payload: chunk))
            var short = OrbitCode.Frame(kind: 0, index: 3, total: 200, session: peer, payload: chunk)
            short.payload = Array(short.payload.prefix(25))
            frames.append(short)
            // A DATA frame of a far round under our own session byte: our reflection, whatever it says.
            frames.append(OrbitCode.Frame(kind: 0, index: 2, total: 200, session: own, payload: chunk))
            return frames
        }

        // MARK: A run

        mutating func run() -> Outcome {
            open(0)
            let total = plan.ticks + plan.calm
            for t in 0 ..< total {
                tick = t
                now = Double(t) * 0.25 + (plan.jitter ? Double(t * 37 % 20) / 100 : 0)
                let calm = t >= plan.ticks
                if t == min(plan.enterB, plan.ticks) { open(1) }
                for who in 0 ... 1 {
                    while let first = phones[who].queue.first, first.due <= t {
                        phones[who].queue.removeFirst()
                        land(who, first.index, first.block)
                    }
                    phones[who].entropy = calm || !plan.stalls.contains { $0.who == who && $0.ticks.contains(t) }
                }
                var deaf = [false, false], frozen = [false, false]
                if !calm {
                    for stall in plan.frozen where stall.ticks.contains(t) {
                        frozen[stall.who] = true
                        deaf[stall.who] = true
                    }
                    for who in plan.restarts[t] ?? [] where phones[who].x != nil { open(who) }
                    for who in plan.taints[t] ?? [] { taint(who) }
                    for hold in plan.held where hold.ticks.contains(t) {
                        taint(hold.who)
                        deaf[hold.who] = true
                    }
                    for gap in plan.deaf where gap.ticks.contains(t) { deaf[gap.who] = true }
                    if phones[1].x != nil {
                        if dice.chance(plan.randomTaint) { taint(Int(dice.next() % 2)) }
                        if dice.chance(plan.randomRestart) { open(Int(dice.next() % 2)) }
                    }
                }
                var deliveries = lateBox
                lateBox = []
                for from in 0 ... 1 {
                    let to = 1 - from
                    let frame = frozen[from] ? onScreen[from] : show(from)
                    onScreen[from] = frame
                    if plan.junk, phones[from].x != nil, !frozen[from] {
                        for frame in junk(for: from) { feed(from, frame, genuine: false) }
                    }
                    if let frame, phones[to].x != nil, !deaf[to], calm || dice.chance(to == 1 ? plan.p.ab : plan.p.ba) {
                        if !calm, dice.chance(plan.late) {
                            lateBox.append((to, frame))
                        } else {
                            deliveries.append((to, frame))
                            if !calm, dice.chance(plan.duplicate) { deliveries.append((to, frame)) }
                        }
                    }
                    guard plan.staggered || from == 1 else { continue }
                    if !calm, deliveries.count > 1, dice.chance(0.5) { deliveries.reverse() }
                    for delivery in deliveries where !deaf[delivery.to] { feed(delivery.to, delivery.frame, genuine: true) }
                    deliveries = []
                }
            }
            finish()
            return out
        }

        /// (a) at the end, twice over: by the bytes, and by use.
        mutating func finish() {
            tick = plan.ticks + plan.calm
            for who in 0 ... 1 {
                let peer = 1 - who
                for index in phones[who].usable.sorted() {
                    guard let mine = phones[who].disk[index] else { continue }       // it dropped the block itself
                    if phones[peer].disk[index] != mine { fail("(a) \(phones[who].name): send-usable \(index) at the end, the peer's copy is gone or differs") }
                }
                for (index, block) in phones[who].disk where !phones[who].book.holds(index) || block.count != 384 {
                    fail("\(phones[who].name): the pad file and the harness disagree about block \(index)")
                }
            }
            // By use: every text cell and every link cell a book will hand out must work in the other.
            let channel = ChannelKeys.directChannelID(PadExchangeAdversaryTests.lowID, PadExchangeAdversaryTests.highID)
            var ids = Dice(plan.seed ^ 0x1D5)
            for who in 0 ... 1 {
                let peer = 1 - who, sender = who == 0 ? PadExchangeAdversaryTests.lowID : PadExchangeAdversaryTests.highID
                for n in 0 ..< 1000 {
                    let id = try! MessageID(bytes: ids.bytes(8)), text = "from \(phones[who].name) #\(n)"
                    guard let sealed = try? phones[who].book.sealText(text, channelID: channel, senderID: sender, messageID: id,
                                                                      timestamp: UInt64(n)) else { break }
                    let opened = phones[peer].book.openText(sealed, channelID: channel, senderID: sender, messageID: id, timestamp: UInt64(n))
                    if opened != .opened(text) { fail("(a) \(phones[who].name): a text sealed with a send-usable cell does not open on the peer") }
                    out.texts += 1
                }
                for _ in 0 ..< 1000 {
                    let offer = try! MessageID(bytes: ids.bytes(8))
                    guard let cell = phones[who].book.reserveLinkCell(for: offer) else { break }
                    if let theirs = phones[peer].book.peerLinkCell(cell.ref) {
                        if theirs.mask != cell.mask || theirs.offerKey != cell.offerKey || theirs.acceptKey != cell.acceptKey {
                            fail("(a) \(phones[who].name): link cell \(cell.ref) has other bytes on the peer")
                        }
                    } else {
                        fail("(a) \(phones[who].name): link cell \(cell.ref) of a send-usable block is not on the peer")
                    }
                    phones[who].book.spendReserved(offerID: offer)
                    phones[peer].book.spendPeerLinkCell(cell.ref)
                    out.linkCells += 1
                }
            }
            // (e)
            let ended = phones.contains { $0.x?.isEnded ?? true }
            if plan.calm >= 100, !ended, out.bothUsableInCalm == 0 {
                fail("(e) no block became send-usable on both phones in \(plan.calm) undisturbed ticks "
                     + "(rounds \(phones[0].x?.round ?? 0) and \(phones[1].x?.round ?? 0))")
            }
        }
    }

    // MARK: - Running plans

    struct Tally {
        var runs = 0, bothUsable = 0, stored = 0, dead = 0, taints = 0, floorDeletions = 0, texts = 0, linkCells = 0
    }

    /// Runs a plan. A violation fails the test with the plan's name and the trace of the same
    /// run, played again with tracing on.
    @discardableResult
    func run(_ plan: Plan, into tally: inout Tally, file: StaticString = #filePath, line: UInt = #line) -> Outcome {
        var world = World(plan)
        let outcome = world.run()
        if !outcome.violations.isEmpty {
            var again = World(plan, tracing: true)
            let traced = again.run()
            let first = traced.trace.firstIndex { $0.contains("!!") } ?? 0
            let window = traced.trace[max(0, first - 40) ... min(traced.trace.count - 1, first + 4)]
            XCTFail("\(plan.name) (seed \(plan.seed)): \(outcome.violations.joined(separator: " | "))\n"
                    + window.joined(separator: "\n"), file: file, line: line)
        }
        tally.runs += 1
        tally.bothUsable += outcome.bothUsable
        tally.stored += outcome.storedBlocks
        tally.dead += outcome.deadBlocks
        tally.taints += outcome.taints
        tally.floorDeletions += outcome.floorDeletions
        tally.texts += outcome.texts
        tally.linkCells += outcome.linkCells
        return outcome
    }

    // MARK: - Start rounds, and one side late

    func testEveryStartingPointAndALateSecondPhone() {
        var tally = Tally()
        let stores: [(a: [UInt16], b: [UInt16])] = [
            ([], []),
            ([0, 1, 2], [0, 1, 2]),
            ([0, 1, 2, 3, 4, 5], []),               // B lost its pad
            ([], [0, 1, 2, 3]),
            ([2, 3, 4, 5], [0, 1, 2, 3, 4, 5]),     // A dropped two blocks B still holds
            ([0, 1, 2, 3], [0, 1, 2, 3, 4, 5, 6]),  // B stored three blocks A never did
            ([4, 5], [8, 9]),                       // nothing in common
            ([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10], [0]),
        ]
        for (n, store) in stores.enumerated() {
            for enter in [0, 1, 2, 5, 13, 37] {
                for delay in [0, 2] {
                    var plan = Plan()
                    plan.name = "start \(n), B enters at \(enter), write delay \(delay)"
                    plan.before = store
                    plan.enterB = enter
                    plan.writeDelay = (delay, delay)
                    let outcome = run(plan, into: &tally)
                    XCTAssertGreaterThanOrEqual(outcome.bothUsable, 4, plan.name)
                    XCTAssertEqual(outcome.taints, 0, plan.name)
                }
            }
        }
        XCTAssertGreaterThan(tally.floorDeletions, 0, "the stores that differ must have exercised the floor")
        XCTAssertGreaterThan(tally.texts, 0)
        XCTAssertGreaterThan(tally.linkCells, 0)
    }

    /// The phone that lost its pad: the other deletes exactly what the first no longer has, and
    /// keeps what both made since.
    func testAPhoneThatLostItsPadMakesTheOtherDropItsOldBlocksAndNoOthers() {
        var plan = Plan()
        plan.name = "lost pad"
        plan.before = ([0, 1, 2, 3, 4, 5], [])
        var world = World(plan)
        let outcome = world.run()
        XCTAssertTrue(outcome.violations.isEmpty, outcome.violations.joined(separator: " | "))
        XCTAssertEqual(outcome.floorDeletions, 6)
        XCTAssertEqual(world.phones[0].disk.keys.min(), 6, "both begin at A's round: the first block they share")
        XCTAssertEqual(world.phones[0].disk.keys.sorted(), world.phones[1].disk.keys.sorted())
        XCTAssertEqual(world.phones[0].book.lowestIndex, 6)
    }

    // MARK: - The end of the index space, and a long jump

    func testTheLastRoundsAndAJumpAcrossTheIndexSpace() {
        var tally = Tally()
        for at in stride(from: 0, to: 80, by: 2) {
            for who in 0 ... 1 {
                var plan = Plan()
                plan.name = "from 0xFFF8, \(who == 0 ? "A" : "B") tainted at \(at)"
                plan.before = ([0xFFF7], [0xFFF7])
                plan.ticks = 230
                plan.calm = 0
                plan.taints = [at: [who]]
                plan.restarts = [at + 9: [1 - who]]
                var world = World(plan)
                let outcome = world.run()
                XCTAssertTrue(outcome.violations.isEmpty, "\(plan.name): \(outcome.violations.joined(separator: " | "))")
                XCTAssertEqual(world.phones[0].x?.round, 0xFFFF, plan.name)
                XCTAssertEqual(world.phones[1].x?.round, 0xFFFF, plan.name)
                XCTAssertTrue(world.phones[0].x?.isEnded ?? false)
                XCTAssertGreaterThanOrEqual(outcome.bothUsable, 3, plan.name)
                XCTAssertNil(world.phones[0].disk[0xFFFF], "no block has the index 0xFFFF")
                tally.bothUsable += outcome.bothUsable
            }
        }
        var plan = Plan()
        plan.name = "A at 102, B at 60002"
        plan.before = ([100, 101], [60_000, 60_001])
        let outcome = run(plan, into: &tally)
        XCTAssertGreaterThanOrEqual(outcome.bothUsable, 4)
        XCTAssertEqual(outcome.floorDeletions, 4, "neither phone holds the other's old blocks: all four go")
    }

    // MARK: - One side making a new exchange object mid-round

    func testOnePhoneRestartingItsExchangeAtEveryTick() {
        var tally = Tally()
        for who in 0 ... 1 {
            for at in 0 ..< 48 {
                for delay in [0, 2] {
                    var plan = Plan()
                    plan.name = "\(who == 0 ? "A" : "B") restarts at tick \(at), write delay \(delay)"
                    plan.ticks = 52
                    plan.restarts = [at: [who]]
                    plan.writeDelay = (delay, delay)
                    plan.staggered = at % 2 == 1
                    run(plan, into: &tally)
                }
            }
        }
        // Twice in a row, both at once, and on a channel that loses frames.
        for at in 0 ..< 48 {
            var plan = Plan()
            plan.ticks = 52
            plan.name = "A restarts at \(at) and \(at + 1)"
            plan.restarts = [at: [0], at + 1: [0]]
            run(plan, into: &tally)
            plan.name = "A restarts at \(at), B at \(at + 3)"
            plan.restarts = [at: [0], at + 3: [1]]
            run(plan, into: &tally)
            plan.name = "both restart at \(at)"
            plan.restarts = [at: [0, 1]]
            run(plan, into: &tally)
            for seed in 1 ... 2 {
                plan.name = "B restarts at \(at), 80 % of frames read"
                plan.seed = UInt64(seed)
                plan.p = (0.8, 0.8)
                plan.restarts = [at: [1]]
                run(plan, into: &tally)
                plan.p = (1, 1)
            }
        }
        XCTAssertGreaterThan(tally.dead, 0, "some restarts must have made the two phones store different blocks")
        XCTAssertGreaterThan(tally.bothUsable, tally.runs * 3)
    }

    // MARK: - Taint

    func testATaintAtEveryTick() {
        var tally = Tally()
        for who in 0 ... 1 {
            for at in 0 ..< 48 {
                for delay in [0, 2] {
                    var plan = Plan()
                    plan.name = "\(who == 0 ? "A" : "B") tainted at tick \(at), write delay \(delay)"
                    plan.ticks = 52
                    plan.taints = [at: [who]]
                    plan.writeDelay = (delay, delay)
                    plan.staggered = at % 2 == 1
                    run(plan, into: &tally)
                }
                var plan = Plan()
                plan.ticks = 52
                plan.name = "\(who == 0 ? "A" : "B") tainted from tick \(at) for 7 ticks"
                plan.held = [(who, at ..< at + 7)]
                run(plan, into: &tally)
                plan.name = "both tainted at tick \(at)"
                plan.held = []
                plan.taints = [at: [0, 1]]
                run(plan, into: &tally)
            }
        }
        XCTAssertGreaterThan(tally.taints, tally.runs / 2)
        XCTAssertGreaterThan(tally.bothUsable, tally.runs * 3)
    }

    func testARestartAndATaintAtEveryPairOfTicks() {
        var tally = Tally()
        for restarted in 0 ... 1 {
            for tainted in 0 ... 1 {
                for i in stride(from: 0, to: 46, by: 5) {
                    for j in stride(from: 1, to: 46, by: 5) {
                        var plan = Plan()
                        plan.name = "\(restarted == 0 ? "A" : "B") restarts at \(i), \(tainted == 0 ? "A" : "B") tainted at \(j)"
                        plan.ticks = 50
                        plan.restarts = [i: [restarted]]
                        plan.taints = [j: [tainted]]
                        plan.writeDelay = (i % 3, j % 2)
                        plan.staggered = (i + j) % 3 == 0
                        run(plan, into: &tally)
                    }
                }
            }
        }
        XCTAssertGreaterThan(tally.bothUsable, tally.runs * 2)
    }

    // MARK: - Writes that fail

    func testAFailedWriteAtEachStore() {
        var tally = Tally()
        for n in 0 ..< 5 {
            for delay in [0, 1, 3] {
                var plan = Plan()
                plan.ticks = 130
                plan.writeDelay = (delay, delay)
                plan.name = "A's write \(n) fails, delay \(delay)"
                plan.failing = ([n], [])
                run(plan, into: &tally)
                plan.name = "B's write \(n) fails, delay \(delay)"
                plan.failing = ([], [n])
                run(plan, into: &tally)
                plan.name = "write \(n) fails on both, delay \(delay)"
                plan.failing = ([n], [n])
                run(plan, into: &tally)
                plan.name = "A's writes \(n) and \(n + 1) fail, B's \(n + 1), delay \(delay)"
                plan.failing = ([n, n + 1], [n + 1])
                run(plan, into: &tally)
                // One phone's write fails at once while the other's is still on its queue: the
                // floor of the first passes a block the second has not finished writing.
                plan.name = "B's write \(n) fails at once, A's writes take \(delay + 3) ticks"
                plan.failing = ([], [n])
                plan.writeDelay = (delay + 3, 0)
                run(plan, into: &tally)
                plan.name = "A's write \(n) fails at once, B's writes take \(delay + 3) ticks"
                plan.failing = ([n], [])
                plan.writeDelay = (0, delay + 3)
                run(plan, into: &tally)
            }
        }
        XCTAssertGreaterThan(tally.floorDeletions, 0, "a block written after the peer's floor passed it must have been deleted")
        XCTAssertGreaterThan(tally.bothUsable, tally.runs * 3)
    }

    // MARK: - Two phones that draw the same bytes

    func testTwoPhonesWhosePoolsGiveTheSameBytesStoreNothing() {
        var tally = Tally()
        for delay in [0, 2] {
            var plan = Plan()
            plan.name = "twin contributions for 70 ticks, write delay \(delay)"
            plan.ticks = 70
            plan.twins = 0 ..< 70
            plan.writeDelay = (delay, delay)
            var world = World(plan)
            let outcome = world.run()
            XCTAssertTrue(outcome.violations.isEmpty, "\(plan.name): \(outcome.violations.joined(separator: " | "))")
            XCTAssertEqual(world.phones[0].disk[0], nil, "round 0 was made of the same bytes twice")
            XCTAssertGreaterThanOrEqual(world.phones[0].disk.keys.min() ?? 0, 3, "and so were the rounds after it")
            XCTAssertGreaterThanOrEqual(outcome.bothUsable, 3, "once the pools differ, blocks are made")
            run(plan, into: &tally)
        }
    }

    // MARK: - Liveness gaps around one second

    func testACameraThatReadsNothingForAboutASecond() {
        for length in 3 ... 5 {
            var tally = Tally()
            for who in [[0], [0, 1]] {
                for at in 0 ..< 44 {
                    var plan = Plan()
                    plan.name = "phones \(who) read nothing for \(length) ticks from tick \(at)"
                    plan.ticks = 52
                    plan.deaf = who.map { ($0, at ..< at + length) }
                    let outcome = run(plan, into: &tally)
                    // Three frames missed: the fourth is read exactly 1.0 s after the last, and
                    // 1.0 s is still live. Four missed: 1.25 s, and whatever was in progress is over.
                    if length == 3 { XCTAssertEqual(outcome.taints, 0, plan.name) }
                    if length >= 4, at >= 2 { XCTAssertGreaterThanOrEqual(outcome.taints, 1, plan.name) }
                }
            }
            XCTAssertGreaterThan(tally.bothUsable, tally.runs * 3)
        }
    }

    /// The app hitches: for a while one phone neither changes its screen nor reads, and the
    /// other goes on reading the frame that is left there. When the first comes back it reads
    /// a frame before its next slot, so it is in `receive` that it finds more than a second
    /// gone: the round it had shown chunks of must be over all the same. (The other phone
    /// never lost it, and is still in that round to say so.)
    func testAPhoneThatStallsAndThenReadsBeforeItShows() {
        for length in [3, 4, 5, 9] {
            var tally = Tally()
            for at in 0 ..< 44 {
                var plan = Plan()
                plan.name = "B does nothing for \(length) ticks from tick \(at), then reads before it shows"
                plan.ticks = 56
                plan.staggered = true
                plan.frozen = [(1, at ..< at + length)]
                let outcome = run(plan, into: &tally)
                if length == 3 { XCTAssertEqual(outcome.taints, 0, plan.name) }
                if length >= 4, at >= 2 { XCTAssertGreaterThanOrEqual(outcome.taints, 1, "\(plan.name): B lost A") }
            }
            XCTAssertGreaterThan(tally.bothUsable, tally.runs * 3)
        }
    }

    func testLivenessEndsStrictlyAfterOneSecond() {
        for last in [0.0, 0.25, 1234.5, 86_400.125] {
            var x = Exchange(localIsLow: true, cardLow: Self.cardLow, cardHigh: Self.cardHigh, startRound: 0, floor: 0)
            let hello = Exchange.frame(.status(.init(round: 0, have: 0, floor: 0)), session: OrbitCode.padSessionHigh)
            XCTAssertTrue(x.receive(hello, now: last).isEmpty)
            XCTAssertTrue(x.isLive(at: last))
            XCTAssertTrue(x.isLive(at: last + 1.0))
            XCTAssertFalse(x.isLive(at: (last + 1.0).nextUp + 0.001))
            XCTAssertFalse(x.isLive(at: last - 0.001), "a clock that went backward is not a reason to show pad")
            var drew = 0
            // At exactly one second it still draws and shows DATA.
            var atOne = x
            let frame = atOne.nextFrame(now: last + 1.0) { drew += 1; return Data(repeating: 7, count: 384) }
            XCTAssertEqual(drew, 1)
            XCTAssertLessThan(frame.index, 16)
            // Past it: a zero STATUS, no draw, and the round the DATA belonged to is over.
            let late = atOne.nextFrame(now: last + 1.5) { drew += 1; return Data(repeating: 8, count: 384) }
            XCTAssertEqual(drew, 1)
            XCTAssertEqual(late.index, 16)
            XCTAssertEqual(atOne.round, 1)
            // And if the clock goes backward: the same.
            var back = x
            _ = back.nextFrame(now: last) { Data(repeating: 9, count: 384) }
            let earlier = back.nextFrame(now: last - 5) { drew += 1; return Data(repeating: 8, count: 384) }
            XCTAssertEqual(earlier.index, 16)
            XCTAssertEqual(back.round, 1)
            XCTAssertEqual(drew, 1)
        }
    }

    // MARK: - What must be ignored

    /// A run fed its own reflections, handshake frames and malformed pad frames at every tick
    /// shows the same frames and gets the same events as the run without them.
    func testReflectionsCardFramesAndMalformedPadFramesChangeNothing() {
        var tally = Tally()
        var plans: [Plan] = []
        var plan = Plan()
        plan.name = "clean"
        plans.append(plan)
        plan.before = ([0, 1, 2, 3], [])
        plan.enterB = 4
        plan.name = "lost pad, late"
        plans.append(plan)
        for seed in 1 ... 12 {
            var plan = Plan()
            plan.name = "lossy"
            plan.seed = UInt64(seed)
            plan.p = (0.7, 0.9)
            plan.ticks = 200
            plan.randomTaint = 0.01
            plan.randomRestart = 0.01
            plan.randomWriteFailure = 0.1
            plan.writeDelay = (seed % 3, seed % 2)
            plan.late = 0.05
            plan.duplicate = 0.2
            plans.append(plan)
        }
        for plan in plans {
            let plain = run(plan, into: &tally)
            var noisy = plan
            noisy.junk = true
            noisy.name += ", with junk"
            let fed = run(noisy, into: &tally)
            XCTAssertEqual(plain.fingerprint, fed.fingerprint, "\(plan.name), seed \(plan.seed): junk changed what was shown or done")
            XCTAssertEqual(plain.bothUsable, fed.bothUsable)
        }
    }

    // MARK: - Everything at once

    func testEverythingAtOnce() {
        var tally = Tally()
        for seed in 0 ..< 90 {
            var plan = Plan()
            plan.seed = UInt64(seed)
            plan.name = "soup"
            plan.ticks = 280
            plan.staggered = seed % 4 >= 2
            let p = [1.0, 0.95, 0.85, 0.7, 0.5][seed % 5]
            plan.p = seed % 3 == 0 ? (p, 1.0) : seed % 3 == 1 ? (p, p) : (1.0, p)
            plan.before = [([], []), ([0, 1], [0, 1]), ([0, 1, 2, 3], []), ([2, 3], [0, 1, 2, 3, 4])][seed % 4]
            plan.enterB = seed % 7
            plan.randomTaint = 0.01
            plan.randomRestart = 0.008
            plan.randomWriteFailure = seed % 2 == 0 ? 0.15 : 0
            plan.writeDelay = (seed % 4, (seed / 4) % 3)
            plan.late = seed % 2 == 0 ? 0 : 0.1
            plan.duplicate = 0.25
            plan.stalls = [(seed % 2, 100 ..< 100 + seed % 40)]
            plan.junk = seed % 6 == 0
            plan.jitter = seed % 3 == 1
            if seed % 10 == 9 { plan.frozen = [(1, 60 ..< 60 + seed % 13)] }
            run(plan, into: &tally)
        }
        XCTAssertGreaterThan(tally.bothUsable, tally.runs * 4)
        XCTAssertGreaterThan(tally.dead, 0)
        XCTAssertGreaterThan(tally.floorDeletions, 0)
        print("PadExchangeAdversaryTests, everything at once: \(tally.runs) runs, \(tally.stored) blocks written, "
              + "\(tally.bothUsable) send-usable on both phones, \(tally.dead) dead, \(tally.taints) rounds abandoned, "
              + "\(tally.floorDeletions) deleted by a floor, \(tally.texts) texts and \(tally.linkCells) link cells used end to end")
    }

    // MARK: - The harness can see a broken exchange

    /// A peer that shows the digest of a block it does not hold, and one that shows a floor above
    /// a block it holds: the harness must report both. (No exchange following §5 does either.)
    func testTheHarnessReportsADigestWithoutABlockAndAFloorAboveAHeldBlock() {
        var plan = Plan()
        plan.calm = 0
        plan.ticks = 0
        plan.before = ([0, 1], [0, 1])
        var world = World(plan)
        world.open(0)
        world.open(1)
        // Round 2 on A, with B's chunks: A stores block 2.
        let hello = Exchange.frame(.status(.init(round: 2, have: 0, floor: 0)), session: OrbitCode.padSessionHigh)
        world.feed(0, hello, genuine: true)
        _ = world.show(0)
        let theirs = [UInt8](world.contributions.bytes(384))
        world.phones[1].everDrawn[2] = [Data(theirs)]
        for i in 0 ..< 16 {
            let frame = Exchange.frame(.data(round: 2, index: i, chunk: Array(theirs[i * 24 ..< i * 24 + 24])), session: OrbitCode.padSessionHigh)
            world.feed(0, frame, genuine: true)
        }
        XCTAssertNotNil(world.phones[0].disk[2])
        XCTAssertTrue(world.out.violations.isEmpty, world.out.violations.joined(separator: " | "))
        // B never stored block 2, yet a STATUS under its session byte carries the right digest.
        let digest = PadBlockDigest.compute(cardLow: Self.cardLow, cardHigh: Self.cardHigh, index: 2, block: world.phones[0].disk[2]!)!
        var lie = Exchange.Status(round: 2, have: 0xFFFF, floor: 0)
        lie.digest = [UInt8](digest)
        world.feed(0, Exchange.frame(.status(lie), session: OrbitCode.padSessionHigh), genuine: true)
        XCTAssertEqual(world.out.violations.count, 1)
        XCTAssertTrue(world.out.violations.first?.contains("(a)") ?? false, world.out.violations.first ?? "")
        // B holds blocks 0 and 1, yet shows a floor of 3.
        let floor = Exchange.frame(.status(.init(round: 3, have: 0, floor: 3)), session: OrbitCode.padSessionHigh)
        world.feed(0, floor, genuine: true)
        XCTAssertTrue(world.out.violations.contains { $0.contains("(g)") }, world.out.violations.joined(separator: " | "))
    }

    // MARK: - The rate under the rules as written

    /// §5.4's figures, measured with the liveness rule of §5.1 in force (a phone that reads
    /// nothing for more than a second abandons its round). Printed for the record; only the
    /// good-channel figures are asserted, loosely.
    func testSecondsPerBlockWithTheLivenessRuleInForce() {
        var lines: [String] = []
        var measured: [Double: Double] = [:]
        for p in [1.0, 0.95, 0.8, 0.6, 0.5] {
            var blocks = 0, ticks = 0, taints = 0
            let runs = p >= 0.9 ? 3 : 12
            for seed in 0 ..< runs {
                var plan = Plan()
                plan.name = "rate at \(p)"
                plan.seed = UInt64(1000 + seed)
                plan.p = (p, p)
                plan.ticks = 1200
                plan.calm = 0
                var tally = Tally()
                let outcome = run(plan, into: &tally)
                blocks += outcome.bothUsable
                ticks += plan.ticks
                taints += outcome.taints
            }
            let seconds = Double(ticks) / 4 / Double(max(1, blocks))
            measured[p] = seconds
            lines.append(String(format: "%3.0f %% of frames read: %6.1f s per block send-usable on both, %.1f rounds abandoned per minute",
                                p * 100, seconds, Double(taints) / (Double(ticks) / 240)))
        }
        print("PadExchangeAdversaryTests, rate with the liveness rule:\n  " + lines.joined(separator: "\n  "))
        XCTAssertLessThan(measured[1.0] ?? 99, 5.6)
        XCTAssertLessThan(measured[0.95] ?? 99, 7.5)
        XCTAssertLessThan(measured[0.8] ?? 99, 10)
    }
}
