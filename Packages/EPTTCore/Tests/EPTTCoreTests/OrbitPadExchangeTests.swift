import XCTest
@testable import EPTTCore

/// The optical pad exchange of PADLINK.md §5: frames, the handshake's part in it, every rule of
/// §5.2 on its own, and (in `OrbitPadSimulationTests`) two phones over a lossy channel.
final class OrbitPadExchangeTests: XCTestCase {
    typealias Exchange = OrbitPadExchange
    static let cardLow = Data("the low phone's card".utf8), cardHigh = Data("the high phone's card".utf8)

    /// A contribution with no two chunks alike.
    static func contribution(_ seed: UInt8) -> Data {
        Data((0 ..< 384).map { UInt8(truncatingIfNeeded: ($0 / 24 + 1) * 37 + $0 * 11 + Int(seed) * 101) })
    }

    static func exchange(low: Bool = true, start: UInt16 = 0, floor: UInt16? = nil) -> Exchange {
        Exchange(localIsLow: low, cardLow: cardLow, cardHigh: cardHigh, startRound: start, floor: floor ?? start)
    }

    static func data(low: Bool, round: UInt16, _ index: Int, of contribution: Data) -> OrbitCode.Frame {
        Exchange.frame(.data(round: round, index: index, chunk: [UInt8](contribution)[index * 24 ..< index * 24 + 24].map { $0 }),
                       session: low ? 0x4C : 0x48)
    }

    static func status(low: Bool, round: UInt16, have: UInt16 = 0, digest: Data? = nil, previous: Data? = nil,
                       floor: UInt16? = nil) -> OrbitCode.Frame {
        var s = Exchange.Status(round: round, have: have, floor: floor ?? 0)
        if let digest { s.digest = [UInt8](digest) }
        if let previous { s.previousDigest = [UInt8](previous) }
        return Exchange.frame(.status(s), session: low ? 0x4C : 0x48)
    }

    static func parsedStatus(_ frame: OrbitCode.Frame) -> Exchange.Status? {
        if case .status(let s)? = Exchange.parse(frame) { return s }
        return nil
    }

    /// The next STATUS the exchange shows at `now` (a live phone shows one after four DATA
    /// frames at most), asking for no contribution.
    static func shownStatus(_ x: inout Exchange, now: Double) -> Exchange.Status? {
        for _ in 0 ..< 6 { if let s = parsedStatus(x.nextFrame(now: now) { nil }) { return s } }
        return nil
    }

    static func isZeroStatus(_ frame: OrbitCode.Frame) -> Bool {
        guard let s = parsedStatus(frame) else { return false }
        return s.digest == [UInt8](repeating: 0, count: 8) && s.previousDigest == [UInt8](repeating: 0, count: 8)
    }

    static func block(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

    static func digest(_ round: UInt16, _ block: Data) -> Data {
        Exchange.blockDigest(cardLow: cardLow, cardHigh: cardHigh, round: round, block: block)!
    }

    /// The low phone, live, with its own contribution drawn and all 16 of the peer's chunks read:
    /// it has just handed block `round` over to be stored. Time stands at `now`.
    struct Stored {
        var x: Exchange
        var now: Double
        var index: UInt16
        var block: Data
    }

    static func untilStore(start: UInt16 = 0, floor: UInt16? = nil, mine: Data = contribution(1),
                           theirs: Data = contribution(2), file: StaticString = #filePath, line: UInt = #line) -> Stored? {
        var x = exchange(start: start, floor: floor)
        let round = x.round
        var now = 0.0
        XCTAssertTrue(x.receive(status(low: false, round: round), now: now).isEmpty, file: file, line: line)
        _ = x.nextFrame(now: now) { mine }
        for i in 0 ..< 16 {
            now += 0.01
            let events = x.receive(data(low: false, round: round, i, of: theirs), now: now)
            if i < 15 {
                XCTAssertTrue(events.isEmpty, file: file, line: line)
            } else if events.count == 1, case .store(let index, let block) = events[0] {
                return Stored(x: x, now: now, index: index, block: block)
            }
        }
        XCTFail("no block was handed over", file: file, line: line)
        return nil
    }

    // MARK: - Orbit frames (§5.1)

    func testConstants() {
        XCTAssertEqual(OrbitCode.padTotal, 200)
        XCTAssertEqual(OrbitCode.padSessionLow, 0x4C)
        XCTAssertEqual(OrbitCode.padSessionHigh, 0x48)
        XCTAssertEqual(OrbitCode.padFrameSeconds, 0.25)
        XCTAssertEqual(Exchange.blockLength, Exchange.chunkCount * Exchange.chunkLength)
        XCTAssertEqual(Self.exchange(low: true).session, 0x4C)
        XCTAssertEqual(Self.exchange(low: true).peerSession, 0x48)
        XCTAssertEqual(Self.exchange(low: false).session, 0x48)
        XCTAssertEqual(Self.exchange(low: false).peerSession, 0x4C)
    }

    func testAPadFrameParsesOnlyAsKind0Total200Index0To16() {
        func parses(kind: UInt8, index: Int, total: Int) -> Bool {
            let f = OrbitCode.Frame(kind: kind, index: index, total: total, session: 0x4C, payload: [1, 2, 3])
            guard let back = OrbitCode.Frame(bytes: f.bytes) else { return false }
            XCTAssertEqual(back, f)
            return true
        }
        for index in 0 ... 16 { XCTAssertTrue(parses(kind: 0, index: index, total: 200), "index \(index)") }
        for index in 17 ... 127 { XCTAssertFalse(parses(kind: 0, index: index, total: 200), "index \(index)") }
        for index in 0 ... 127 { XCTAssertFalse(parses(kind: 1, index: index, total: 200), "kind 1, index \(index)") }
        // Every other total above 127 stays refused, whatever the rest says.
        for total in Array(128 ... 199) + Array(201 ... 255) {
            for index in [0, 5, 16, 17, 127] {
                XCTAssertFalse(parses(kind: 0, index: index, total: total), "total \(total)")
                XCTAssertFalse(parses(kind: 1, index: index, total: total), "total \(total)")
            }
        }
        // And everything that parsed before still does, exactly as before.
        XCTAssertFalse(parses(kind: 0, index: 0, total: 0))
        for total in 1 ... 127 {
            for kind in [UInt8(0), 1] {
                XCTAssertTrue(parses(kind: kind, index: total - 1, total: total))
                XCTAssertFalse(parses(kind: kind, index: total, total: total))
            }
        }
        XCTAssertTrue(OrbitCode.Frame(kind: 0, index: 3, total: 200, session: 1, payload: []).isPad)
        XCTAssertFalse(OrbitCode.Frame(kind: 0, index: 3, total: 17, session: 0x4C, payload: []).isPad)
    }

    func testPadFramesSurviveTheCamera() {
        // The same synthetic camera as the handshake's tests: rotated, mirrored, tilted, blurred.
        let chunk = Self.data(low: true, round: 0x0102, 15, of: Self.contribution(3))
        let status = Self.status(low: false, round: 0xFFFE, have: 0x8001, digest: Data((1 ... 8).map { UInt8($0) }),
                                 previous: Data((11 ... 18).map { UInt8($0) }), floor: 0x0304)
        var camera = OrbitCodeTests.Camera(width: 400, height: 320, diameter: 220, angle: 0.4, mirror: true, tilt: (0.15, -0.1), blur: 1)
        for (i, frame) in [chunk, status].enumerated() {
            camera.angle += 1.3
            camera.seed = UInt64(i + 40)
            let read = OrbitCode.read(luma: camera.view(frame), width: camera.width, height: camera.height)
            XCTAssertEqual(read, frame)
            XCTAssertEqual(read?.isPad, true)
            XCTAssertNotNil(read.flatMap(Exchange.parse))
        }
    }

    func testDataFrameLayout() {
        let c = Self.contribution(4)
        for index in 0 ..< 16 {
            let f = Self.data(low: true, round: 0xA1B2, index, of: c)
            XCTAssertEqual(f.kind, 0)
            XCTAssertEqual(f.total, 200)
            XCTAssertEqual(f.index, index)
            XCTAssertEqual(f.session, 0x4C)
            XCTAssertEqual(f.payload.count, 26)
            XCTAssertEqual(Array(f.payload[0 ..< 2]), [0xA1, 0xB2], "round, big-endian")
            XCTAssertEqual(Data(f.payload[2...]), c.subdata(in: 24 * index ..< 24 * index + 24), "chunk i is bytes 24i ..< 24i + 24")
            XCTAssertEqual(Exchange.parse(f), .data(round: 0xA1B2, index: index, chunk: Array(f.payload[2...])))
        }
    }

    func testStatusFrameLayout() {
        let d = Data([0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7]), p = Data([0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7])
        let f = Self.status(low: false, round: 0x1234, have: 0x8005, digest: d, previous: p, floor: 0x0A0B)
        XCTAssertEqual(f.kind, 0)
        XCTAssertEqual(f.total, 200)
        XCTAssertEqual(f.index, 16)
        XCTAssertEqual(f.session, 0x48)
        XCTAssertEqual(f.payload, [0x12, 0x34,                     // round c
                                   0x80, 0x05,                     // have: chunks 0, 2 and 15
                                   0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7,   // D(c)
                                   0xE0, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7,   // D(c − 1)
                                   0x0A, 0x0B,                     // floor
                                   0x01,                           // version
                                   0, 0, 0])
        let s = Self.parsedStatus(f)
        XCTAssertEqual(s?.round, 0x1234)
        XCTAssertEqual(s?.have, 0x8005)
        XCTAssertEqual(s?.digest, [UInt8](d))
        XCTAssertEqual(s?.previousDigest, [UInt8](p))
        XCTAssertEqual(s?.floor, 0x0A0B)
    }

    func testHaveBitIIsOneShiftedByI() {
        var x = Self.exchange()
        let c = Self.contribution(5)
        var expected: UInt16 = 0
        for i in [3, 0, 15, 8] {
            _ = x.receive(Self.data(low: false, round: 0, i, of: c), now: 0)
            expected |= 1 << UInt16(i)
            XCTAssertEqual(Self.shownStatus(&x, now: 0)?.have, expected)
        }
        XCTAssertEqual(expected, 0x8109)
    }

    func testAStatusOfAnotherVersionOrWithPaddingOrAFloorAboveItsRoundIsIgnored() {
        let good = Self.status(low: false, round: 7, have: 1, floor: 7)
        XCTAssertNotNil(Exchange.parse(good))
        for (offset, value) in [(22, UInt8(0)), (22, 2), (22, 0xFF), (23, 1), (24, 1), (25, 0x80)] {
            var bad = good
            bad.payload[offset] = value
            XCTAssertNil(Exchange.parse(bad), "byte \(offset) = \(value)")
            var x = Self.exchange()
            XCTAssertTrue(x.receive(bad, now: 0).isEmpty)
            XCTAssertEqual(x.round, 0, "it must not move the round")
            XCTAssertFalse(x.isLive(at: 0), "nor make us live")
            XCTAssertFalse(x.peerSeen)
        }
        XCTAssertNil(Exchange.parse(Self.status(low: false, round: 7, floor: 8)), "no sender holds a block above its own round")
        var x = Self.exchange(start: 4, floor: 0)
        XCTAssertTrue(x.receive(Self.status(low: false, round: 4, floor: 5), now: 0).isEmpty, "so nothing is dropped on its word")
        XCTAssertFalse(x.peerSeen)
    }

    func testOnlyWellFormedPadFramesAreRead() {
        let good = Self.data(low: false, round: 0, 2, of: Self.contribution(6))
        XCTAssertNotNil(Exchange.parse(good))
        var kind1 = good; kind1.kind = 1
        var total = good; total.total = 17
        var index = good; index.index = 17
        var negative = good; negative.index = -1
        var short = good; short.payload = Array(short.payload.prefix(25))
        var long = good; long.payload.append(0)
        var empty = good; empty.payload = []
        var shortStatus = Self.status(low: false, round: 0); shortStatus.payload = Array(shortStatus.payload.prefix(22))
        for bad in [kind1, total, index, negative, short, long, empty, shortStatus] {
            XCTAssertNil(Exchange.parse(bad))
            var x = Self.exchange()
            XCTAssertTrue(x.receive(bad, now: 0).isEmpty)
            XCTAssertFalse(x.peerSeen)
            XCTAssertEqual(x.progress.chunksHeld, 0)
        }
    }

    // MARK: - The block digest

    func testBlockDigestVectors() {
        // Computed with python3 hashlib:
        //   sha256(b"NXTPTT pad block" + card_low + card_high + struct.pack(">H", r) + block).digest()[:8]
        let low = Data(0 ..< 40), high = Data("the high phone's card".utf8)
        let block = Data((0 ..< 384).map { UInt8(($0 * 7 + 3) & 0xFF) })
        XCTAssertEqual(Exchange.blockDigest(cardLow: low, cardHigh: high, round: 0x0102, block: block)?.hex, "91252da65c9a5519")
        XCTAssertEqual(Exchange.blockDigest(cardLow: Data(), cardHigh: Data(), round: 0xFFFE,
                                            block: Data(repeating: 0xA5, count: 384))?.hex, "1dd94fcce6920a28")
        // The cards' order and the round are part of it.
        XCTAssertEqual(Exchange.blockDigest(cardLow: high, cardHigh: low, round: 0x0102, block: block)?.hex, "dded50cb36f0fa55")
        XCTAssertEqual(Exchange.blockDigest(cardLow: low, cardHigh: high, round: 0x0103, block: block)?.hex, "d3b9cccb23086174")
    }

    func testAnAllZeroDigestIsShownAsOne() {
        // Zero means "no digest" on the wire. (No block with such a hash is known: the rule is
        // tested on the eight bytes themselves.)
        XCTAssertEqual(Exchange.nonZero(Data(count: 8)), Data([0, 0, 0, 0, 0, 0, 0, 1]))
        for other in [Data([0, 0, 0, 0, 0, 0, 0, 2]), Data([1, 0, 0, 0, 0, 0, 0, 0]), Data([0, 0, 0, 0, 0, 0, 0, 1]),
                      Data(repeating: 0xFF, count: 8)] {
            XCTAssertEqual(Exchange.nonZero(other), other)
        }
    }

    func testBlockDigestRefusesAnythingBut384Bytes() {
        for count in [0, 1, 383, 385, 768] {
            XCTAssertNil(Exchange.blockDigest(cardLow: Data(), cardHigh: Data(), round: 0, block: Data(count: count)))
        }
    }

    // MARK: - The handshake's part

    private func card(_ name: String) throws -> ContactCard {
        try ContactCard(signing: LocalIdentity.generate(), name: name, timestamp: 1_900_000_000,
                        reachability: Reachability(apnsTopic: "app.nxtptt.NXTPTT", relayMailbox: .random(count: 16)))
    }

    private func completed() throws -> (a: OrbitHandshake, b: OrbitHandshake, alice: ContactCard, bob: ContactCard) {
        let alice = try card("Alice"), bob = try card("Bob")
        var a = OrbitHandshake(card: alice, session: 1), b = OrbitHandshake(card: bob, session: 2)
        for _ in 0 ..< 3 where !(a.isComplete && b.isComplete) {
            for f in b.frames { _ = a.receive(f) }
            for f in a.frames { _ = b.receive(f) }
        }
        XCTAssertTrue(a.isComplete && b.isComplete)
        return (a, b, alice, bob)
    }

    func testHandshakeIgnoresPadFramesInEveryState() throws {
        let alice = try card("Alice"), bob = try card("Bob")
        // A whole "card" of pad frames under one session byte, as an older build would collect it.
        let c = Self.contribution(7)
        var pad = (0 ..< 16).map { Self.data(low: false, round: 0, $0, of: c) } + [Self.status(low: false, round: 0)]
        pad += pad.map { var f = $0; f.session = 1; return f }       // and under our own handshake byte
        func feed(_ h: inout OrbitHandshake, file: StaticString = #filePath, line: UInt = #line) {
            let frames = h.frames, peer = h.peer, complete = h.isComplete, has = h.peerHasOurs, collected = h.collected
            for f in pad { XCTAssertNil(h.receive(f), file: file, line: line) }
            XCTAssertEqual(h.collected.have, collected.have, file: file, line: line)
            XCTAssertEqual(h.collected.of, collected.of, file: file, line: line)
            XCTAssertEqual(h.frames, frames, file: file, line: line)
            XCTAssertEqual(h.peer, peer, file: file, line: line)
            XCTAssertEqual(h.isComplete, complete, file: file, line: line)
            XCTAssertEqual(h.peerHasOurs, has, file: file, line: line)
        }
        // Nothing read yet.
        var a = OrbitHandshake(card: alice, session: 1)
        feed(&a)
        XCTAssertEqual(a.collected.have, 0)
        XCTAssertEqual(a.collected.of, 0, "a pad frame must never start a collection")
        // Half a card read.
        var b = OrbitHandshake(card: bob, session: 2)
        let half = b.frames.prefix(3)
        for f in half { _ = a.receive(f) }
        let collected = a.collected
        feed(&a)
        XCTAssertEqual(a.collected.have, collected.have)
        XCTAssertEqual(a.collected.of, collected.of)
        // The peer's card held, no ACK yet.
        for f in b.frames { _ = a.receive(f) }
        XCTAssertNotNil(a.peer)
        feed(&a)
        // Complete.
        for f in a.frames { _ = b.receive(f) }
        for f in b.frames { _ = a.receive(f) }
        XCTAssertTrue(a.isComplete)
        feed(&a)
        // An ACK seen before the card.
        var d = OrbitHandshake(card: bob, session: 9)
        for f in a.frames { _ = d.receive(f) }
        feed(&d)
        // And the handshake still completes afterwards.
        var e = OrbitHandshake(card: alice, session: 1), g = OrbitHandshake(card: bob, session: 2)
        for _ in 0 ..< 3 where !(e.isComplete && g.isComplete) {
            for f in pad { _ = e.receive(f); _ = g.receive(f) }
            for f in g.frames { _ = e.receive(f) }
            for f in e.frames { _ = g.receive(f) }
        }
        XCTAssertTrue(e.isComplete && g.isComplete)
    }

    func testHandshakeGivesThePadPhaseBothCardsInIdentityOrder() throws {
        let alice = try card("Alice"), bob = try card("Bob")
        var a = OrbitHandshake(card: alice, session: 1), b = OrbitHandshake(card: bob, session: 2)
        XCTAssertNil(a.localIsLow)
        XCTAssertNil(a.cardLow)
        XCTAssertNil(a.cardHigh)
        for f in b.frames { _ = a.receive(f) }
        XCTAssertNotNil(a.peer)
        XCTAssertNil(a.localIsLow, "not before the handshake is complete")
        XCTAssertNil(a.cardLow)
        for f in a.frames { _ = b.receive(f) }
        for f in b.frames { _ = a.receive(f) }
        XCTAssertTrue(a.isComplete && b.isComplete)

        let aliceIsLow = alice.id.bytes.lexicographicallyPrecedes(bob.id.bytes)
        XCTAssertEqual(a.localIsLow, aliceIsLow)
        XCTAssertEqual(b.localIsLow, !aliceIsLow)
        XCTAssertEqual(a.cardLow, aliceIsLow ? alice.encoded : bob.encoded)
        XCTAssertEqual(a.cardHigh, aliceIsLow ? bob.encoded : alice.encoded)
        XCTAssertEqual(b.cardLow, a.cardLow, "both phones hold the same bytes")
        XCTAssertEqual(b.cardHigh, a.cardHigh)
    }

    func testCardFramesAreToldFromEverythingElse() throws {
        let (a, b, alice, _) = try completed()
        let ours = OrbitHandshake.split(kind: 0, session: 1, message: alice.encoded)
        let theirs = OrbitHandshake(card: try card("Bob again"), session: 2).frames
        for f in theirs { XCTAssertTrue(a.isCardFrame(f), "a card frame from the peer: it started over") }
        for f in ours { XCTAssertFalse(a.isCardFrame(f), "our own card in the other phone's glass") }
        for f in ours { XCTAssertTrue(b.isCardFrame(f)) }
        XCTAssertEqual(a.frames.count, 1)
        XCTAssertFalse(a.isCardFrame(a.frames[0]), "an ACK is not a card frame")
        XCTAssertFalse(a.isCardFrame(b.frames[0]))
        XCTAssertFalse(a.isCardFrame(Self.data(low: false, round: 0, 0, of: Self.contribution(8))), "nor is a pad frame")
        XCTAssertFalse(a.isCardFrame(Self.status(low: true, round: 0)))
        // The same session byte as ours but other content is somebody else's card.
        var other = ours[0]
        other.payload[3] ^= 1
        XCTAssertTrue(a.isCardFrame(other))
    }

    // MARK: - Showing (rule 2), liveness

    func testOnlyAZeroDigestStatusUntilThePeerShowsAPadFrame() {
        var x = Self.exchange(low: false, start: 6, floor: 2)
        var asked = 0
        for tick in 0 ..< 40 {
            let f = x.nextFrame(now: Double(tick) * 0.25) { asked += 1; return Self.contribution(1) }
            XCTAssertEqual(f.session, 0x48)
            XCTAssertEqual(f.index, 16)
            XCTAssertEqual(Self.parsedStatus(f), Exchange.Status(round: 6, have: 0, floor: 2))
        }
        XCTAssertEqual(asked, 0, "no contribution is drawn for a phone that has shown nothing")
        XCTAssertFalse(x.peerSeen)
        XCTAssertFalse(x.progress.isLive)
    }

    func testWhileLiveItShowsItsChunksInOrderWithAStatusAfterEveryFourth() {
        var x = Self.exchange()
        let mine = Self.contribution(1)
        var asked = 0, shown: [String] = []
        for tick in 0 ..< 45 {
            let now = Double(tick) * 0.25
            _ = x.receive(Self.status(low: false, round: 0), now: now)
            let f = x.nextFrame(now: now) { asked += 1; return mine }
            XCTAssertEqual(f.session, 0x4C)
            switch Exchange.parse(f) {
            case .data(let round, let index, let chunk)?:
                XCTAssertEqual(round, 0)
                XCTAssertEqual(Data(chunk), mine.subdata(in: 24 * index ..< 24 * index + 24))
                shown.append("\(index)")
            case .status(let s)?:
                XCTAssertEqual(s, Exchange.Status(round: 0, have: 0, floor: 0))
                shown.append("S")
            case nil:
                XCTFail("unreadable frame")
            }
        }
        XCTAssertEqual(asked, 1, "one contribution for the round")
        XCTAssertEqual(shown.joined(separator: " "),
                       "0 1 2 3 S 4 5 6 7 S 8 9 10 11 S 12 13 14 15 S 0 1 2 3 S 4 5 6 7 S 8 9 10 11 S 12 13 14 15 S 0 1 2 3 S")
    }

    func testItShowsOnlyTheChunksThePeerLacks() {
        var x = Self.exchange()
        var shown: [Int] = []
        for tick in 0 ..< 20 {
            let now = Double(tick) * 0.25
            _ = x.receive(Self.status(low: false, round: 0, have: 0xFFFF & ~(1 << 2 | 1 << 9 | 1 << 15)), now: now)
            if case .data(_, let index, _)? = Exchange.parse(x.nextFrame(now: now) { Self.contribution(1) }) { shown.append(index) }
        }
        XCTAssertEqual(shown, [2, 9, 15, 2, 9, 15, 2, 9, 15, 2, 9, 15, 2, 9, 15, 2])
        XCTAssertEqual(x.progress.chunksDelivered, 13)
        // Nothing to send: STATUS only.
        for tick in 20 ..< 30 {
            let now = Double(tick) * 0.25
            _ = x.receive(Self.status(low: false, round: 0, have: 0xFFFF), now: now)
            XCTAssertNotNil(Self.parsedStatus(x.nextFrame(now: now) { Self.contribution(1) }))
        }
        // A `have` for another round says nothing about this one.
        var y = Self.exchange(start: 2)
        _ = y.receive(Self.status(low: false, round: 1, have: 0xFFFF), now: 0)
        XCTAssertEqual(y.round, 2)
        if case .data(let round, let index, _)? = Exchange.parse(y.nextFrame(now: 0) { Self.contribution(1) }) {
            XCTAssertEqual(round, 2)
            XCTAssertEqual(index, 0)
        } else {
            XCTFail("expected DATA")
        }
    }

    func testWithoutAContributionItShowsStatusAndAsksAgainNextSlot() {
        var x = Self.exchange()
        var asked = 0
        for tick in 0 ..< 8 {
            let now = Double(tick) * 0.25
            _ = x.receive(Self.status(low: false, round: 0), now: now)
            XCTAssertNotNil(Self.parsedStatus(x.nextFrame(now: now) { asked += 1; return nil }))
            XCTAssertTrue(x.progress.waitingForEntropy)
        }
        XCTAssertEqual(asked, 8)
        // A contribution of the wrong length is no contribution.
        for wrong in [0, 383, 385] {
            XCTAssertNotNil(Self.parsedStatus(x.nextFrame(now: 1.75) { Data(count: wrong) }))
            XCTAssertTrue(x.progress.waitingForEntropy)
        }
        var later = 0
        for tick in 8 ..< 20 {
            let now = Double(tick) * 0.25
            _ = x.receive(Self.status(low: false, round: 0), now: now)
            _ = x.nextFrame(now: now) { later += 1; return Self.contribution(1) }
            XCTAssertFalse(x.progress.waitingForEntropy)
        }
        XCTAssertEqual(later, 1, "never asked again for a round once it has one")
    }

    func testLivenessLastsOneSecond() {
        var x = Self.exchange()
        XCTAssertFalse(x.isLive(at: 0))
        _ = x.receive(Self.status(low: false, round: 0), now: 10)
        XCTAssertTrue(x.peerSeen)
        XCTAssertTrue(x.isLive(at: 10))
        XCTAssertTrue(x.isLive(at: 11), "within the last second")
        XCTAssertFalse(x.isLive(at: 11.01))
        XCTAssertFalse(x.isLive(at: 9.99), "a clock that ran backwards is not trusted")
        XCTAssertFalse(x.isLive(at: .nan))
        // Any pad frame from the peer counts, even one for a round we have left.
        var y = Self.exchange(start: 4)
        _ = y.receive(Self.data(low: false, round: 2, 0, of: Self.contribution(2)), now: 3)
        XCTAssertTrue(y.isLive(at: 3.5))
        XCTAssertEqual(y.progress.chunksHeld, 0)
    }

    func testLosingLivenessShowsOnlyZeroStatusAndAbandonsTheRound() {
        var x = Self.exchange()
        let peer = Self.contribution(2)
        var drawn: [Data] = []
        func draw() -> Data { drawn.append(Self.contribution(UInt8(10 + drawn.count))); return drawn[drawn.count - 1] }
        _ = x.receive(Self.data(low: false, round: 0, 4, of: peer), now: 0)
        for tick in 0 ... 4 {       // t = 0 … 1.0: still live
            let f = x.nextFrame(now: Double(tick) * 0.25, contribution: draw)
            XCTAssertFalse(Self.isZeroStatus(f) && tick < 4, "tick \(tick)")
        }
        XCTAssertEqual(x.round, 0)
        XCTAssertEqual(x.progress.chunksHeld, 1)
        // t = 1.25: more than a second since the peer's last frame.
        for tick in 5 ..< 12 {
            let f = x.nextFrame(now: Double(tick) * 0.25, contribution: draw)
            XCTAssertEqual(Self.parsedStatus(f), Exchange.Status(round: 1, have: 0, floor: 1), "tick \(tick)")
        }
        XCTAssertEqual(x.round, 1, "c becomes c + 1, once")
        XCTAssertEqual(x.progress.chunksHeld, 0, "its chunks are discarded")
        XCTAssertEqual(drawn.count, 1)
        // Live again: a new contribution for the new round, never the old one.
        _ = x.receive(Self.status(low: false, round: 1), now: 3)
        guard case .data(let round, let index, let chunk)? = Exchange.parse(x.nextFrame(now: 3, contribution: draw)) else {
            return XCTFail("expected DATA")
        }
        XCTAssertEqual(round, 1)
        XCTAssertEqual(drawn.count, 2)
        XCTAssertEqual(Data(chunk), drawn[1].subdata(in: 24 * index ..< 24 * index + 24))
    }

    func testLivenessLostIsNoticedWhenAFrameArrivesToo() {
        // No slot fell between the two frames: the round in progress is abandoned all the same.
        var x = Self.exchange()
        _ = x.receive(Self.data(low: false, round: 0, 0, of: Self.contribution(2)), now: 0)
        XCTAssertEqual(x.progress.chunksHeld, 1)
        _ = x.receive(Self.data(low: false, round: 0, 1, of: Self.contribution(2)), now: 1.5)
        XCTAssertEqual(x.round, 1)
        XCTAssertEqual(x.progress.chunksHeld, 0, "the late frame belonged to the round that was abandoned")
        XCTAssertTrue(x.isLive(at: 1.5))
    }

    // MARK: - Rules 3 and 4

    func testAnyFrameNamingAHigherRoundMovesUsAndLowerDataIsIgnored() {
        var x = Self.exchange(start: 2)
        let peer = Self.contribution(2)
        _ = x.receive(Self.data(low: false, round: 2, 0, of: peer), now: 0)
        var drawn = 0
        _ = x.nextFrame(now: 0) { drawn += 1; return Self.contribution(1) }
        XCTAssertEqual(x.progress.chunksHeld, 1)
        // DATA for a higher round: c = q, the old round's chunks forgotten, the frame handled.
        _ = x.receive(Self.data(low: false, round: 5, 7, of: peer), now: 0.1)
        XCTAssertEqual(x.round, 5)
        XCTAssertEqual(Self.shownStatus(&x, now: 0.1)?.have, 1 << 7)
        // STATUS for a higher round too.
        _ = x.receive(Self.status(low: false, round: 9, floor: 0), now: 0.2)
        XCTAssertEqual(x.round, 9)
        XCTAssertEqual(x.progress.chunksHeld, 0)
        // A new contribution for the new round.
        _ = x.nextFrame(now: 0.2) { drawn += 1; return Self.contribution(3) }
        XCTAssertEqual(drawn, 2)
        // DATA for a round below ours: ignored.
        _ = x.receive(Self.data(low: false, round: 8, 1, of: peer), now: 0.3)
        _ = x.receive(Self.data(low: false, round: 0, 1, of: peer), now: 0.3)
        XCTAssertEqual(x.round, 9)
        XCTAssertEqual(x.progress.chunksHeld, 0)
        // A STATUS for a round below ours does not move us back.
        _ = x.receive(Self.status(low: false, round: 3), now: 0.4)
        XCTAssertEqual(x.round, 9)
    }

    func testADifferentChunkForAFilledSlotStartsThePeersRoundAgain() {
        var x = Self.exchange()
        let first = Self.contribution(2), second = Self.contribution(3)
        for i in 0 ..< 5 { _ = x.receive(Self.data(low: false, round: 0, i, of: first), now: 0) }
        XCTAssertEqual(x.progress.chunksHeld, 5)
        // The same chunk again: nothing changes.
        _ = x.receive(Self.data(low: false, round: 0, 3, of: first), now: 0)
        XCTAssertEqual(x.progress.chunksHeld, 5)
        // A different one: what we held belongs to a contribution the peer no longer has.
        _ = x.receive(Self.data(low: false, round: 0, 3, of: second), now: 0)
        XCTAssertEqual(Self.shownStatus(&x, now: 0)?.have, 1 << 3)

        // The block is then made of the second contribution only.
        let mine = Self.contribution(1)
        _ = x.nextFrame(now: 0) { mine }
        var stored: Data?
        for i in 0 ..< 16 {
            for event in x.receive(Self.data(low: false, round: 0, i, of: second), now: 0) {
                if case .store(let index, let block) = event { XCTAssertEqual(index, 0); stored = block }
            }
        }
        XCTAssertEqual(stored, Self.block(mine, second))
    }

    // MARK: - Rule 5: storing

    func testTheBlockIsTheXorOfTheTwoContributionsWhicheverPhoneWeAre() {
        let mine = Self.contribution(1), theirs = Self.contribution(2)
        let s = Self.untilStore(mine: mine, theirs: theirs)
        XCTAssertEqual(s?.index, 0)
        XCTAssertEqual(s?.block, Self.block(mine, theirs))
        XCTAssertEqual(s?.block.count, 384)

        // The high phone computes the same block from the same two contributions.
        var y = Self.exchange(low: false)
        _ = y.receive(Self.status(low: true, round: 0), now: 0)
        _ = y.nextFrame(now: 0) { theirs }
        var block: Data?
        for i in 0 ..< 16 {
            for event in y.receive(Self.data(low: true, round: 0, i, of: mine), now: 0) {
                if case .store(_, let b) = event { block = b }
            }
        }
        XCTAssertEqual(block, s?.block)
    }

    func testNothingIsStoredUntilBothContributionsAreWhole() {
        // All 16 chunks but no contribution of our own: nothing.
        var x = Self.exchange()
        let theirs = Self.contribution(2)
        for i in 0 ..< 16 { XCTAssertTrue(x.receive(Self.data(low: false, round: 0, i, of: theirs), now: 0).isEmpty) }
        XCTAssertEqual(x.progress.chunksHeld, 16)
        _ = x.nextFrame(now: 0) { nil }
        XCTAssertTrue(x.receive(Self.status(low: false, round: 0), now: 0).isEmpty)
        // The contribution arrives; the block is handed over at the next frame read.
        let mine = Self.contribution(1)
        _ = x.nextFrame(now: 0.25) { mine }
        let events = x.receive(Self.status(low: false, round: 0), now: 0.25)
        guard events.count == 1, case .store(let index, let block) = events[0] else { return XCTFail("expected a block") }
        XCTAssertEqual(index, 0)
        XCTAssertEqual(block, Self.block(mine, theirs))

        // Our contribution and 15 chunks: nothing.
        var y = Self.exchange()
        _ = y.receive(Self.status(low: false, round: 0), now: 0)
        _ = y.nextFrame(now: 0) { mine }
        for i in 0 ..< 15 { XCTAssertTrue(y.receive(Self.data(low: false, round: 0, i, of: theirs), now: 0).isEmpty) }
        for i in 0 ..< 15 { XCTAssertTrue(y.receive(Self.data(low: false, round: 0, i, of: theirs), now: 0).isEmpty) }
    }

    func testABlockWhoseTwoContributionsAreEqualIsNeverStored() {
        // Our own contribution coming back under the peer's session byte: the block would be zero.
        var x = Self.exchange()
        let mine = Self.contribution(1)
        _ = x.receive(Self.status(low: false, round: 0), now: 0)
        _ = x.nextFrame(now: 0) { mine }
        for i in 0 ..< 16 {
            let events = x.receive(Self.data(low: false, round: 0, i, of: mine), now: 0)
            XCTAssertTrue(events.isEmpty, "chunk \(i)")
        }
        XCTAssertEqual(x.round, 1, "the round is abandoned")
        XCTAssertEqual(x.progress.chunksHeld, 0)
        XCTAssertEqual(x.progress.stored, 0)
        guard case .data(let round, _, _)? = Exchange.parse(x.nextFrame(now: 0) { Self.contribution(3) }) else {
            return XCTFail("live: it goes on with a new contribution for the next round")
        }
        XCTAssertEqual(round, 1)
    }

    func testTheDigestIsShownOnlyAfterTheWriteSucceeded() {
        guard var s = Self.untilStore() else { return }
        let digest = [UInt8](Self.digest(0, s.block))
        // Handed over, outcome unknown: no digest, on any slot, and none from the peer is acted on.
        for _ in 0 ..< 12 {
            s.now += 0.05
            XCTAssertTrue(s.x.receive(Self.status(low: false, round: 0, have: 0xFFFF, digest: Data(digest)), now: s.now).isEmpty)
            let f = s.x.nextFrame(now: s.now) { nil }
            XCTAssertEqual(Self.parsedStatus(f), Exchange.Status(round: 0, have: 0xFFFF, floor: 0))
        }
        XCTAssertEqual(s.x.round, 0)
        // The write succeeded: now it is shown.
        s.x.stored(index: 0, ok: true)
        XCTAssertEqual(s.x.progress.stored, 1)
        let after = Self.shownStatus(&s.x, now: s.now)
        XCTAssertEqual(after?.digest, digest)
        XCTAssertEqual(after?.previousDigest, [UInt8](repeating: 0, count: 8), "D(c − 1) is zero when c = 0")
        XCTAssertEqual(after?.have, 0xFFFF, "and we still say we hold the peer's chunks")
    }

    func testAFailedWriteLeavesTheRoundUnfinishedAndItsDigestIsNeverShown() {
        guard var s = Self.untilStore() else { return }
        s.x.stored(index: 0, ok: false)
        XCTAssertEqual(s.x.round, 1, "the index is not tried again")
        XCTAssertEqual(s.x.progress.stored, 0)
        // Neither as D(c) of the old round nor as D(c − 1) of the new one.
        for _ in 0 ..< 8 {
            s.now += 0.05
            _ = s.x.receive(Self.status(low: false, round: 1, digest: nil, previous: Self.digest(0, s.block)), now: s.now)
            XCTAssertEqual(Self.shownStatus(&s.x, now: s.now), Exchange.Status(round: 1, have: 0, floor: 1))
        }
        XCTAssertEqual(s.x.progress.sendUsable, 0)
        // The peer's chunks of the failed round are gone: sending them again cannot bring it back.
        for i in 0 ..< 16 { XCTAssertTrue(s.x.receive(Self.data(low: false, round: 0, i, of: Self.contribution(2)), now: s.now).isEmpty) }
        // A late "it worked after all" changes nothing.
        s.x.stored(index: 0, ok: true)
        XCTAssertEqual(s.x.progress.stored, 0)
        XCTAssertEqual(Self.parsedStatus(s.x.nextFrame(now: 99) { nil }), Exchange.Status(round: 1, have: 0, floor: 1))
    }

    func testStoredForAnIndexThatIsNotWaitingChangesNothing() {
        var x = Self.exchange()
        x.stored(index: 0, ok: true)
        x.stored(index: 7, ok: true)
        x.stored(index: 0, ok: false)
        XCTAssertEqual(x.round, 0)
        XCTAssertEqual(x.progress.stored, 0)
        _ = x.receive(Self.status(low: false, round: 0), now: 0)
        XCTAssertEqual(Self.parsedStatus(x.nextFrame(now: 0) { nil }), Exchange.Status(round: 0, have: 0, floor: 0))

        guard var s = Self.untilStore() else { return }
        s.x.stored(index: 1, ok: true)          // not the index that was handed over
        XCTAssertEqual(Self.shownStatus(&s.x, now: s.now)?.digest, [UInt8](repeating: 0, count: 8))
        s.x.stored(index: 0, ok: true)
        s.x.stored(index: 0, ok: false)         // a second answer for the same index
        XCTAssertEqual(s.x.round, 0)
        XCTAssertEqual(Self.shownStatus(&s.x, now: s.now)?.digest, [UInt8](Self.digest(0, s.block)))
    }

    func testABlockIsHandedOverOnceAndAStoredRoundIgnoresOtherChunks() {
        guard var s = Self.untilStore() else { return }
        let other = Self.contribution(9)
        // Before and after the write is confirmed: the same chunks again, different chunks,
        // a whole different contribution. Never a second block, and `have` never falls.
        for confirmed in [false, true] {
            if confirmed { s.x.stored(index: 0, ok: true) }
            for pass in 0 ..< 3 {
                for i in 0 ..< 16 {
                    s.now += 0.01
                    let events = s.x.receive(Self.data(low: false, round: 0, i, of: pass == 1 ? Self.contribution(2) : other), now: s.now)
                    XCTAssertTrue(events.isEmpty, "confirmed \(confirmed), pass \(pass), chunk \(i)")
                    XCTAssertEqual(s.x.progress.chunksHeld, 16)
                }
                XCTAssertTrue(s.x.receive(Self.status(low: false, round: 0), now: s.now).isEmpty)
            }
        }
        XCTAssertEqual(Self.shownStatus(&s.x, now: s.now)?.digest, [UInt8](Self.digest(0, s.block)),
                       "the digest is still the first block's")
        XCTAssertEqual(s.x.progress.stored, 1)
    }

    // MARK: - Rules 6 and 7: digests

    func testSendUsableOnlyOnAnEqualDigestOfAStoredBlock() {
        guard var s = Self.untilStore() else { return }
        let ours = Self.digest(0, s.block)
        s.x.stored(index: 0, ok: true)
        // A zero digest says nothing.
        XCTAssertTrue(s.x.receive(Self.status(low: false, round: 0, have: 0xFFFF), now: s.now).isEmpty)
        XCTAssertEqual(s.x.round, 0, "rule 7 needs a non-zero D(c)")
        // The equal digest: send-usable, and the round is finished.
        let events = s.x.receive(Self.status(low: false, round: 0, have: 0xFFFF, digest: ours), now: s.now)
        guard events.count == 1, case .sendUsable(let index) = events[0] else { return XCTFail("expected send-usable") }
        XCTAssertEqual(index, 0)
        XCTAssertEqual(s.x.round, 1)
        XCTAssertEqual(s.x.progress.sendUsable, 1)
        // Once: the same STATUS again reports nothing new.
        XCTAssertTrue(s.x.receive(Self.status(low: false, round: 0, have: 0xFFFF, digest: ours), now: s.now).isEmpty)
        XCTAssertTrue(s.x.receive(Self.status(low: false, round: 1, previous: ours), now: s.now).isEmpty)
        // In the next round our STATUS carries it as D(c − 1).
        let shown = Self.shownStatus(&s.x, now: s.now)
        XCTAssertEqual(shown?.round, 1)
        XCTAssertEqual(shown?.digest, [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(shown?.previousDigest, [UInt8](ours))
    }

    func testADifferentDigestMakesTheRoundDeadForGood() {
        for flipped in [0, 7] {
            guard var s = Self.untilStore() else { return }
            let ours = Self.digest(0, s.block)
            var theirs = ours
            theirs[flipped] ^= 0x01
            s.x.stored(index: 0, ok: true)
            let events = s.x.receive(Self.status(low: false, round: 0, have: 0xFFFF, digest: theirs), now: s.now)
            guard events.count == 1, case .dead(let index) = events[0] else { return XCTFail("expected dead") }
            XCTAssertEqual(index, 0)
            XCTAssertEqual(s.x.round, 1, "rule 7: a non-zero D(c), equal or not")
            // The right digest afterwards does not revive it.
            XCTAssertTrue(s.x.receive(Self.status(low: false, round: 1, previous: ours), now: s.now).isEmpty)
            XCTAssertTrue(s.x.receive(Self.status(low: false, round: 0, digest: ours), now: s.now).isEmpty)
            XCTAssertEqual(s.x.progress.sendUsable, 0)
            XCTAssertEqual(s.x.progress.dead, 1)
        }
    }

    func testAMismatchAfterAMatchChangesNothing() {
        guard var s = Self.untilStore() else { return }
        let ours = Self.digest(0, s.block)
        s.x.stored(index: 0, ok: true)
        XCTAssertEqual(s.x.receive(Self.status(low: false, round: 0, digest: ours), now: s.now).count, 1)
        var other = ours
        other[2] ^= 0xFF
        XCTAssertTrue(s.x.receive(Self.status(low: false, round: 1, previous: other), now: s.now).isEmpty)
        XCTAssertEqual(s.x.progress.dead, 0)
    }

    func testTheDigestOfThePreviousRoundConfirmsItAfterAJump() {
        // The peer finished round 0 first and moved on; we learn its digest from D(c − 1).
        guard var s = Self.untilStore() else { return }
        let ours = Self.digest(0, s.block)
        s.x.stored(index: 0, ok: true)
        XCTAssertTrue(s.x.receive(Self.data(low: false, round: 1, 0, of: Self.contribution(5)), now: s.now).isEmpty)
        XCTAssertEqual(s.x.round, 1)
        let events = s.x.receive(Self.status(low: false, round: 1, previous: ours), now: s.now)
        guard events.count == 1, case .sendUsable(let index) = events[0] else { return XCTFail("expected send-usable") }
        XCTAssertEqual(index, 0)
        XCTAssertEqual(s.x.round, 1, "confirming the previous round does not end this one")
        XCTAssertEqual(s.x.progress.chunksHeld, 1)
    }

    func testADigestForABlockWeDoNotHoldDoesNothing() {
        var x = Self.exchange(start: 4, floor: 0)
        let any = Data((1 ... 8).map { UInt8($0) })
        XCTAssertTrue(x.receive(Self.status(low: false, round: 4, digest: any, previous: any), now: 0).isEmpty)
        XCTAssertEqual(x.round, 4, "rule 7 needs our block c stored as well")
        XCTAssertEqual(x.progress.sendUsable, 0)
        XCTAssertEqual(x.progress.dead, 0)
        // Two rounds on, the block of round c − 2 cannot be confirmed any more: only {q, q − 1}.
        guard var s = Self.untilStore() else { return }
        let ours = Self.digest(0, s.block)
        s.x.stored(index: 0, ok: true)
        _ = s.x.receive(Self.status(low: false, round: 2), now: s.now)
        XCTAssertEqual(s.x.round, 2)
        XCTAssertTrue(s.x.receive(Self.status(low: false, round: 2, digest: ours, previous: ours), now: s.now).isEmpty)
        XCTAssertEqual(s.x.progress.sendUsable, 0)
    }

    // MARK: - Floor

    func testFloorIsTheLowestBlockHeldOrOurRoundIfNone() {
        var x = Self.exchange(start: 6, floor: 6)                // holds none
        XCTAssertEqual(Self.parsedStatus(x.nextFrame(now: 0) { nil })?.floor, 6)
        _ = x.receive(Self.status(low: false, round: 9, floor: 9), now: 0)
        XCTAssertEqual(Self.shownStatus(&x, now: 0)?.floor, 9, "it follows our round")

        var y = Self.exchange(start: 6, floor: 3)                // holds 3 … 5
        _ = y.receive(Self.status(low: false, round: 9, floor: 0), now: 0)
        XCTAssertEqual(Self.shownStatus(&y, now: 0)?.floor, 3)

        // A first block stored in this exchange becomes the floor.
        guard var s = Self.untilStore(start: 4, floor: 4) else { return }
        XCTAssertEqual(Self.shownStatus(&s.x, now: s.now)?.floor, 4)
        s.x.stored(index: 4, ok: true)
        _ = s.x.receive(Self.status(low: false, round: 7, floor: 0), now: s.now)
        XCTAssertEqual(Self.shownStatus(&s.x, now: s.now)?.floor, 4)
    }

    func testBlocksBelowThePeersFloorAreDropped() {
        var x = Self.exchange(start: 8, floor: 2)                // holds 2 … 7
        // A floor at or below ours drops nothing.
        XCTAssertTrue(x.receive(Self.status(low: false, round: 8, floor: 0), now: 0).isEmpty)
        XCTAssertTrue(x.receive(Self.status(low: false, round: 8, floor: 2), now: 0).isEmpty)
        // Above it: the app deletes them.
        var events = x.receive(Self.status(low: false, round: 8, floor: 5), now: 0)
        guard events.count == 1, case .dropBelow(let floor) = events[0] else { return XCTFail("expected a drop") }
        XCTAssertEqual(floor, 5)
        XCTAssertEqual(Self.shownStatus(&x, now: 0)?.floor, 5)
        XCTAssertTrue(x.receive(Self.status(low: false, round: 8, floor: 5), now: 0).isEmpty, "once")
        // The peer lost its whole pad: its floor is its round, above everything we hold.
        events = x.receive(Self.status(low: false, round: 8, floor: 8), now: 0)
        guard events.count == 1, case .dropBelow(let all) = events[0] else { return XCTFail("expected a drop") }
        XCTAssertEqual(all, 8)
        XCTAssertEqual(Self.shownStatus(&x, now: 0)?.floor, 8, "we hold none now: our own round")
        // A phone that holds nothing has nothing to drop.
        var y = Self.exchange(start: 0)
        XCTAssertTrue(y.receive(Self.status(low: false, round: 6, floor: 6), now: 0).isEmpty)
    }

    func testABlockBelowThePeersFloorIsNeverConfirmed() {
        // We stored block 0; the peer never did and holds nothing: its floor is its round, 1.
        guard var s = Self.untilStore() else { return }
        let ours = Self.digest(0, s.block)
        s.x.stored(index: 0, ok: true)
        let events = s.x.receive(Self.status(low: false, round: 1, floor: 1), now: s.now)
        guard events.count == 1, case .dropBelow(let floor) = events[0] else { return XCTFail("expected a drop") }
        XCTAssertEqual(floor, 1)
        XCTAssertTrue(s.x.receive(Self.status(low: false, round: 1, previous: ours, floor: 1), now: s.now).isEmpty)
        let shown = Self.shownStatus(&s.x, now: s.now)
        XCTAssertEqual(shown?.previousDigest, [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(shown?.floor, 1)
    }

    // MARK: - Taint

    func testTaintAbandonsTheRoundAndShowsOnlyZeroStatusUntilLiveAgain() {
        var x = Self.exchange()
        var drawn = 0
        _ = x.receive(Self.data(low: false, round: 0, 0, of: Self.contribution(2)), now: 0)
        XCTAssertNil(Self.parsedStatus(x.nextFrame(now: 0) { drawn += 1; return Self.contribution(1) }))
        x.taint(now: 0.1)
        XCTAssertEqual(x.round, 1)
        XCTAssertFalse(x.isLive(at: 0.1), "the frame read before the taint no longer counts")
        for tick in 1 ..< 10 {
            let f = x.nextFrame(now: Double(tick) * 0.25) { drawn += 1; return Self.contribution(3) }
            XCTAssertEqual(Self.parsedStatus(f), Exchange.Status(round: 1, have: 0, floor: 1))
        }
        XCTAssertEqual(drawn, 1)
        // With nothing in progress a second taint does not burn another index.
        x.taint(now: 3)
        x.taint(now: 3)
        XCTAssertEqual(x.round, 1)
        // Live again.
        _ = x.receive(Self.status(low: false, round: 1), now: 3)
        XCTAssertNil(Self.parsedStatus(x.nextFrame(now: 3) { drawn += 1; return Self.contribution(3) }))
        XCTAssertEqual(drawn, 2)
    }

    func testATaintedRoundNeverBecomesSendUsableEvenIfItsBlockWasStored() {
        for confirmedFirst in [true, false] {
            guard var s = Self.untilStore() else { return }
            let ours = Self.digest(0, s.block)
            if confirmedFirst { s.x.stored(index: 0, ok: true) }
            s.x.taint(now: s.now)
            if !confirmedFirst { s.x.stored(index: 0, ok: true) }
            XCTAssertEqual(s.x.round, 1)
            // Live again, and the peer shows the right digest in every way it can.
            XCTAssertTrue(s.x.receive(Self.status(low: false, round: 1, previous: ours), now: s.now).isEmpty)
            XCTAssertTrue(s.x.receive(Self.status(low: false, round: 0, digest: ours), now: s.now).isEmpty)
            XCTAssertEqual(s.x.progress.sendUsable, 0)
            // And we never show ours again, so the peer cannot count on it either.
            let shown = Self.shownStatus(&s.x, now: s.now)
            XCTAssertEqual(shown?.round, 1)
            XCTAssertEqual(shown?.previousDigest, [UInt8](repeating: 0, count: 8), "confirmed first: \(confirmedFirst)")
            // The block is on disk all the same: it counts for the floor.
            XCTAssertEqual(shown?.floor, 0)
        }
    }

    func testBlocksOfEarlierRoundsStayValidThroughATaint() {
        // Round 0 stored and left (the peer moved on); nothing of round 1 exists yet.
        guard var s = Self.untilStore() else { return }
        let ours = Self.digest(0, s.block)
        s.x.stored(index: 0, ok: true)
        _ = s.x.receive(Self.status(low: false, round: 1), now: s.now)
        s.x.taint(now: s.now)
        XCTAssertEqual(s.x.round, 1)
        XCTAssertTrue(Self.isZeroStatus(s.x.nextFrame(now: s.now) { nil }))
        let events = s.x.receive(Self.status(low: false, round: 1, previous: ours), now: s.now + 0.1)
        guard events.count == 1, case .sendUsable(let index) = events[0] else { return XCTFail("expected send-usable") }
        XCTAssertEqual(index, 0)
    }

    // MARK: - Reflection, the end, the start

    func testOurOwnReflectionChangesNothing() {
        guard var s = Self.untilStore() else { return }
        s.x.stored(index: 0, ok: true)
        let ours = Self.digest(0, s.block)
        let untouched = s.x
        // Everything the peer could say, under our own session byte.
        var mirrored: [OrbitCode.Frame] = (0 ..< 16).map { Self.data(low: true, round: 0, $0, of: Self.contribution(9)) }
        mirrored += (0 ..< 16).map { Self.data(low: true, round: 3, $0, of: Self.contribution(9)) }
        mirrored.append(Self.status(low: true, round: 0, have: 0xFFFF, digest: ours))
        mirrored.append(Self.status(low: true, round: 7, floor: 7))
        for f in mirrored {
            XCTAssertTrue(s.x.receive(f, now: s.now).isEmpty)
            XCTAssertEqual(s.x.progress, untouched.progress)
        }
        var a = s.x, b = untouched
        for tick in 0 ..< 12 {
            let now = s.now + Double(tick) * 0.25
            XCTAssertEqual(a.nextFrame(now: now) { nil }, b.nextFrame(now: now) { nil })
        }
        // And a reflection does not keep a phone live.
        var y = Self.exchange()
        _ = y.receive(Self.status(low: true, round: 0), now: 0)
        XCTAssertFalse(y.isLive(at: 0))
        XCTAssertFalse(y.peerSeen)
        // Nor does a frame under any other session byte.
        var stranger = Self.status(low: false, round: 4)
        stranger.session = 0x11
        XCTAssertTrue(y.receive(stranger, now: 0).isEmpty)
        XCTAssertEqual(y.round, 0)
        XCTAssertFalse(y.peerSeen)
    }

    func testHandshakeFramesAreNotPadFrames() throws {
        let (a, _, _, _) = try completed()
        var x = Self.exchange()
        for var f in a.frames + OrbitHandshake(card: try card("C"), session: 0x48).frames {
            f.session = 0x48
            XCTAssertTrue(x.receive(f, now: 0).isEmpty)
        }
        XCTAssertFalse(x.peerSeen)
        XCTAssertEqual(x.round, 0)
    }

    func testRoundsEndAt0xFFFF() {
        // Started with the index space used up: it never asks for a contribution.
        var x = Self.exchange(start: 0xFFFF, floor: 0)
        XCTAssertTrue(x.isEnded)
        var asked = 0
        for tick in 0 ..< 8 {
            let now = Double(tick) * 0.25
            for i in 0 ..< 16 { XCTAssertTrue(x.receive(Self.data(low: false, round: 0xFFFF, i, of: Self.contribution(2)), now: now).isEmpty) }
            let f = x.nextFrame(now: now) { asked += 1; return Self.contribution(1) }
            XCTAssertEqual(Self.parsedStatus(f), Exchange.Status(round: 0xFFFF, have: 0, floor: 0))
        }
        XCTAssertEqual(asked, 0)
        x.taint(now: 2)
        XCTAssertEqual(x.round, 0xFFFF)

        // The last round that exists is 0xFFFE; finishing it ends the exchange.
        guard var s = Self.untilStore(start: 0xFFFE, floor: 0xFFFE) else { return }
        XCTAssertEqual(s.index, 0xFFFE)
        s.x.stored(index: 0xFFFE, ok: true)
        let ours = Self.digest(0xFFFE, s.block)
        XCTAssertEqual(s.x.receive(Self.status(low: false, round: 0xFFFE, digest: ours, floor: 0xFFFE), now: s.now).count, 1)
        XCTAssertEqual(s.x.round, 0xFFFF)
        XCTAssertTrue(s.x.isEnded)
        XCTAssertTrue(s.x.progress.isEnded)
        let shown = Self.parsedStatus(s.x.nextFrame(now: s.now) { asked += 1; return Self.contribution(1) })
        XCTAssertEqual(shown?.round, 0xFFFF)
        XCTAssertEqual(shown?.previousDigest, [UInt8](ours), "the peer can still confirm the last block")
        XCTAssertEqual(asked, 0)

        // A frame naming 0xFFFF ends it too, and a taint or a failed write at the end cannot wrap.
        var y = Self.exchange(start: 10)
        _ = y.receive(Self.status(low: false, round: 0xFFFF, floor: 0), now: 0)
        XCTAssertTrue(y.isEnded)
        guard var t = Self.untilStore(start: 0xFFFE, floor: 0xFFFE) else { return }
        t.x.stored(index: 0xFFFE, ok: false)
        XCTAssertEqual(t.x.round, 0xFFFF)
        t.x.taint(now: t.now)
        t.x.stored(index: 0xFFFF, ok: false)
        XCTAssertEqual(t.x.round, 0xFFFF)
    }

    func testEveryExchangeBeginsWithALinkBlock() {
        XCTAssertEqual(Self.exchange(start: 0).round, 0)
        XCTAssertEqual(Self.exchange(start: 6).round, 6)
        XCTAssertEqual(Self.exchange(start: 7).round, 8, "an odd start is raised to the next even round")
        XCTAssertEqual(Self.exchange(start: 0xFFFD).round, 0xFFFE)
        XCTAssertEqual(Self.exchange(start: 0xFFFF).round, 0xFFFF)
        // Whatever the start was raised to, "holds none" is judged by what the caller passed.
        var x = Self.exchange(start: 7, floor: 7)
        XCTAssertEqual(Self.parsedStatus(x.nextFrame(now: 0) { nil })?.floor, 8)
        var y = Self.exchange(start: 7, floor: 6)
        XCTAssertEqual(Self.parsedStatus(y.nextFrame(now: 0) { nil })?.floor, 6)
    }

    // MARK: - Hygiene

    func testNothingSecretIsPrintedOrReflected() {
        let mine = Self.contribution(1), theirs = Self.contribution(2)
        var x = Self.exchange()
        _ = x.receive(Self.status(low: false, round: 0), now: 0)
        _ = x.nextFrame(now: 0) { mine }
        for i in 0 ..< 10 { _ = x.receive(Self.data(low: false, round: 0, i, of: theirs), now: 0) }
        var text = "\(x) " + String(reflecting: x)
        dump(x, to: &text)
        XCTAssertEqual(Mirror(reflecting: x).children.map(\.label), ["progress"])
        for secret in [mine.prefix(6).hex, theirs.prefix(6).hex, Self.cardLow.hex] { XCTAssertFalse(text.contains(secret)) }
        for name in ["mine", "theirs", "digest", "card"] { XCTAssertFalse(text.contains(name), name) }
    }

    func testAnAbandonedRoundsContributionIsNeverShownAgain() {
        // After a taint, a jump, a failed write or the end of a round, no frame carries a chunk
        // of the old contribution: it is gone from the exchange.
        let old = Self.contribution(1), fresh = Self.contribution(3)
        var afterTaint = Self.exchange(), afterJump = Self.exchange()
        for i in 0 ..< 2 {
            var x = Self.exchange()
            _ = x.receive(Self.status(low: false, round: 0), now: 0)
            _ = x.nextFrame(now: 0) { old }
            if i == 0 { x.taint(now: 0); afterTaint = x } else { _ = x.receive(Self.status(low: false, round: 4), now: 0); afterJump = x }
        }
        for var x in [afterTaint, afterJump] {
            for tick in 0 ..< 40 {
                let now = Double(tick) * 0.25
                _ = x.receive(Self.status(low: false, round: x.round), now: now)
                if case .data(_, let index, let chunk)? = Exchange.parse(x.nextFrame(now: now) { fresh }) {
                    XCTAssertEqual(Data(chunk), fresh.subdata(in: 24 * index ..< 24 * index + 24))
                }
            }
        }
    }
}

// MARK: - Two phones

/// Two phones facing each other, as a deterministic simulation: every 0.25 s tick each side shows
/// `nextFrame` and the other reads it with probability `p`. Storage is a dictionary per side that
/// outlives its exchange object, as the pad file does. Ported from the design review's `sim.py`
/// (its "v2" rules are §5.2), with what the specification added since: liveness, taint, floors.
///
/// Checked on every run:
/// (a) whenever a side is told `.sendUsable(r)`, the other side's storage holds a byte-identical
///     block r (and still does at the end, unless the side itself has dropped it);
/// (b) while both stay, blocks keep completing: no deadlock;
/// (c) no index is ever written with two different contents on one side, and `.store` is never
///     emitted for an index the side already stored or was already handed;
/// (d) nothing but zero-digest STATUS frames is produced while not live, a DATA frame carries
///     only the contribution drawn for its round, and a tainted round never becomes send-usable;
/// (e) a side's own frames read back (its reflection) change nothing.
final class OrbitPadSimulationTests: XCTestCase {
    typealias Exchange = OrbitPadExchange

    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {            // SplitMix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func chance(_ p: Double) -> Bool { Double(next() >> 11) / Double(1 << 53) < p }
        mutating func bytes(_ count: Int) -> Data { Data((0 ..< count).map { _ in UInt8(truncatingIfNeeded: next()) }) }
    }

    /// One phone: an exchange object, and the storage that outlives it.
    struct Phone {
        let name: String
        let low: Bool
        var exchange: Exchange?
        var present = true
        var entropy = true
        var writeFailure = 0.0
        var writeDelay = 0

        // The pad file.
        var storage: [UInt16: Data] = [:]
        var highestEver: UInt16?
        /// The highest floor the peer has shown: the app keeps nothing below it.
        var dropFloor: UInt16 = 0
        var written: [UInt16: [Data]] = [:]
        var pending: [(due: Int, index: UInt16, block: Data)] = []

        // What the phone was told (`handed`: by the exchange object it has now).
        var handed = Set<UInt16>()
        var usable = Set<UInt16>()
        var dead = Set<UInt16>()

        // The harness's own account of the exchange object, independent of its internals.
        var lastRead: Double?
        var drawn: [UInt16: Data] = [:]
        var tainted = Set<UInt16>()

        var startRound: UInt16 {
            guard let top = highestEver else { return 0 }
            return top % 2 == 0 ? top + 2 : top + 1
        }

        mutating func open() {
            let start = startRound
            exchange = Exchange(localIsLow: low, cardLow: OrbitPadExchangeTests.cardLow, cardHigh: OrbitPadExchangeTests.cardHigh,
                                startRound: start, floor: storage.keys.min() ?? start)
            present = true
            lastRead = nil
            drawn = [:]
            tainted = []
            handed = []
        }

        func live(_ now: Double) -> Bool { lastRead.map { now - $0 <= 1.0 } ?? false }
    }

    struct Scenario {
        var p = 0.8
        var ticks = 400
        /// Blocks from an earlier pairing: indexes 0 ..< n on each side, identical where both hold them.
        var before = (a: 0, b: 0)
        var bEntersAt = 0
        var stallA: Range<Int>?
        /// Each tick, one side (or both) is tainted, replaced or leaves with this probability.
        var taint = 0.0, replaceOne = 0.0, replaceBoth = 0.0
        var bLeaves = false
        var writeFailure = 0.0
        var writeDelay = 0
        var reflections = 0.1
        /// (b): with both phones there and nothing disturbing them (no taint, no loss of
        /// liveness, no stall, no replacement), a block is stored or confirmed within this many
        /// ticks. Without loss a block takes 21; the longest wait seen at p = 0.5 is 47.
        var deadlockAfter = 150
    }

    struct Result {
        var violations: [String] = []
        var usable = (a: 0, b: 0)
        var both = 0
        var storedOnly = 0
        var taints = 0
        var endRound: UInt16 = 0
        /// The most ticks between two blocks stored or confirmed, while nothing disturbed the phones.
        var longestWait = 0
    }

    struct Simulation {
        var a = Phone(name: "A", low: true), b = Phone(name: "B", low: false)
        var random: Generator
        var scenario: Scenario
        var result = Result()
        var tick = 0
        var lastProgress = 0
        var leaveAt: Int?

        init(seed: UInt64, scenario: Scenario) {
            random = Generator(state: seed &* 0x1234_5678_9ABC_DEF1 &+ 99)
            self.scenario = scenario
            for r in 0 ..< max(scenario.before.a, scenario.before.b) {
                let block = random.bytes(384), index = UInt16(r)
                if r < scenario.before.a { a.storage[index] = block; a.highestEver = index; a.written[index] = [block] }
                if r < scenario.before.b { b.storage[index] = block; b.highestEver = index; b.written[index] = [block] }
            }
            a.writeFailure = scenario.writeFailure
            b.writeFailure = scenario.writeFailure
            a.writeDelay = scenario.writeDelay
            b.writeDelay = scenario.writeDelay
            open(true)
            b.present = false
            if scenario.bLeaves { leaveAt = 40 + Int(random.next() % UInt64(max(1, scenario.ticks - 80))) }
        }

        mutating func progress() {
            result.longestWait = max(result.longestWait, tick - lastProgress)
            lastProgress = tick
        }

        mutating func fail(_ what: String) {
            if result.violations.count < 5 { result.violations.append("t=\(tick): \(what)") }
        }

        mutating func with<T>(_ first: Bool, _ body: (inout Phone, inout Phone, inout Simulation) -> T) -> T {
            var me = first ? a : b, peer = first ? b : a
            defer { if first { a = me; b = peer } else { b = me; a = peer } }
            return body(&me, &peer, &self)
        }

        /// A fresh exchange object for one side, as the app makes it: after the writes still on
        /// its queue have landed, with the start round and the floor read from the pad file.
        mutating func open(_ first: Bool) {
            with(first) { me, _, sim in
                for write in me.pending { sim.write(write.index, write.block, on: &me) }
                me.pending = []
                me.open()
            }
        }

        /// The write the app does on its own queue, and its answer to the exchange.
        mutating func write(_ index: UInt16, _ block: Data, on me: inout Phone) {
            var ok = !random.chance(me.writeFailure)
            // The pad book refuses an index it has ever held, and an all-zero block.
            if me.storage[index] != nil || (me.highestEver.map { index <= $0 } ?? false) || !block.contains(where: { $0 != 0 }) { ok = false }
            if ok {
                me.storage[index] = block
                me.highestEver = index
                me.written[index, default: []].append(block)
                // A drop that was queued behind this write deletes it again.
                if index < me.dropFloor { me.storage[index] = nil }
                progress()
            } else {
                lastProgress = tick         // a failed write costs a round: a disturbance, not a deadlock
            }
            me.exchange?.stored(index: index, ok: ok)
        }

        mutating func handle(_ events: [Exchange.Event], me: inout Phone, peer: inout Phone) {
            for event in events {
                switch event {
                case .store(let index, let block):
                    if me.handed.contains(index) || me.written[index] != nil || (me.highestEver.map { index <= $0 } ?? false) {
                        fail("\(me.name): .store for index \(index) again")
                    }
                    if block.count != 384 { fail("\(me.name): block of \(block.count) bytes") }
                    me.handed.insert(index)
                    if me.writeDelay == 0 {
                        write(index, block, on: &me)
                    } else {
                        me.pending.append((tick + me.writeDelay, index, block))
                    }
                case .sendUsable(let index):
                    guard let mine = me.storage[index] else { fail("\(me.name): send-usable \(index) but not stored"); continue }
                    if peer.storage[index] != mine { fail("\(me.name): send-usable \(index), the peer \(peer.storage[index] == nil ? "holds none" : "differs")") }
                    if me.tainted.contains(index) || peer.tainted.contains(index) { fail("\(me.name): tainted round \(index) became send-usable") }
                    if me.dead.contains(index) { fail("\(me.name): dead round \(index) became send-usable") }
                    if !me.usable.insert(index).inserted { fail("\(me.name): send-usable \(index) twice") }
                    progress()
                case .dead(let index):
                    if me.usable.contains(index) { fail("\(me.name): send-usable round \(index) became dead") }
                    me.dead.insert(index)
                case .dropBelow(let floor):
                    me.dropFloor = max(me.dropFloor, floor)
                    for index in me.storage.keys where index < floor { me.storage[index] = nil }
                }
            }
        }

        /// One side shows a frame. Returns nil if the phone is not there.
        mutating func show(_ first: Bool, now: Double) -> OrbitCode.Frame? {
            with(first) { me, _, sim in
                guard me.present, var exchange = me.exchange else { return nil }
                let live = me.live(now), before = exchange.round
                // Liveness lost with a contribution drawn: the round must be abandoned.
                let mustAbandon = !live && me.lastRead != nil && me.drawn[before] != nil && before < 0xFFFF
                if !live { me.lastRead = nil }
                var drawnNow: Data?
                let entropy = me.entropy
                let frame = exchange.nextFrame(now: now) {
                    guard entropy else { return nil }
                    drawnNow = sim.random.bytes(384)
                    return drawnNow
                }
                // Only a taint (liveness lost) moves the round while showing.
                if exchange.round != before {
                    if live { sim.fail("\(me.name): round moved while showing") }
                    me.tainted.insert(before)
                    sim.result.taints += 1
                } else if mustAbandon {
                    sim.fail("\(me.name): liveness lost and round \(before) not abandoned")
                }
                if !live { sim.lastProgress = sim.tick }
                if let drawnNow {
                    if !live { sim.fail("\(me.name): contribution drawn while not live") }
                    if me.drawn[exchange.round] != nil { sim.fail("\(me.name): two contributions for round \(exchange.round)") }
                    me.drawn[exchange.round] = drawnNow
                }
                if frame.session != (me.low ? 0x4C : 0x48) || !frame.isPad { sim.fail("\(me.name): not a pad frame of ours") }
                switch Exchange.parse(frame) {
                case .data(let round, let index, let chunk)?:
                    if !live { sim.fail("\(me.name): DATA while not live") }
                    if round != exchange.round { sim.fail("\(me.name): DATA for round \(round) in round \(exchange.round)") }
                    if me.drawn[round]?.subdata(in: index * 24 ..< index * 24 + 24) != Data(chunk) {
                        sim.fail("\(me.name): DATA that is not chunk \(index) of this round's contribution")
                    }
                case .status(let s)?:
                    let zero = [UInt8](repeating: 0, count: 8)
                    if !live, s.digest != zero || s.previousDigest != zero { sim.fail("\(me.name): digest while not live") }
                    if s.round != exchange.round { sim.fail("\(me.name): STATUS for another round") }
                    for (r, digest) in [(Int(s.round), s.digest), (Int(s.round) - 1, s.previousDigest)] where digest != zero {
                        guard r >= 0, let block = me.storage[UInt16(r)] else { sim.fail("\(me.name): digest of a block not on disk"); continue }
                        if Data(digest) != OrbitPadExchangeTests.digest(UInt16(r), block) { sim.fail("\(me.name): wrong digest for \(r)") }
                        if me.tainted.contains(UInt16(r)) { sim.fail("\(me.name): digest of a tainted round") }
                    }
                    if let lowest = me.storage.keys.min(), s.floor > lowest { sim.fail("\(me.name): floor \(s.floor) above a block it holds (\(lowest))") }
                case nil:
                    sim.fail("\(me.name): unreadable frame")
                }
                // (e) Its own reflection, now and then: nothing may change.
                if sim.random.chance(sim.scenario.reflections) {
                    var mirrored = exchange
                    if !mirrored.receive(frame, now: now).isEmpty { sim.fail("\(me.name): its reflection produced events") }
                    var x = mirrored, y = exchange
                    if mirrored.progress != exchange.progress || x.nextFrame(now: now, contribution: { nil }) != y.nextFrame(now: now, contribution: { nil }) {
                        sim.fail("\(me.name): its reflection changed it")
                    }
                }
                me.exchange = exchange
                return frame
            }
        }

        mutating func read(_ first: Bool, _ frame: OrbitCode.Frame, now: Double) {
            with(first) { me, peer, sim in
                guard me.present, var exchange = me.exchange else { return }
                let before = exchange.round
                let wasLive = me.live(now)
                let events = exchange.receive(frame, now: now)
                me.exchange = exchange
                if !wasLive, me.lastRead != nil, exchange.round != before { me.tainted.insert(before) }
                me.lastRead = now
                sim.handle(events, me: &me, peer: &peer)
            }
        }

        mutating func taint(_ first: Bool, now: Double) {
            with(first) { me, _, sim in
                guard me.present, var exchange = me.exchange else { return }
                let before = exchange.round
                exchange.taint(now: now)
                if exchange.round != before { me.tainted.insert(before) }
                me.exchange = exchange
                me.lastRead = nil
                sim.result.taints += 1
            }
        }

        mutating func run() -> Result {
            for t in 0 ..< scenario.ticks {
                tick = t
                let now = Double(t) * 0.25
                var disturbed = false
                if t == scenario.bEntersAt { open(false) }
                a.entropy = !(scenario.stallA?.contains(t) ?? false)
                if !a.entropy { disturbed = true }
                if t == leaveAt { b.present = false }
                // Writes that were on the app's queue.
                for first in [true, false] {
                    with(first) { me, _, sim in
                        let due = me.pending.filter { $0.due <= t }
                        me.pending.removeAll { $0.due <= t }
                        for write in due { sim.write(write.index, write.block, on: &me) }
                    }
                }
                if a.present, b.present {
                    if random.chance(scenario.taint) { taint(random.chance(0.5), now: now); disturbed = true }
                    if random.chance(scenario.replaceOne) { open(random.chance(0.5)); disturbed = true }
                    if random.chance(scenario.replaceBoth) { open(true); open(false); disturbed = true }
                }
                let fromA = show(true, now: now), fromB = show(false, now: now)
                if let fromB, a.present, random.chance(scenario.p) { read(true, fromB, now: now) }
                if let fromA, b.present, random.chance(scenario.p) { read(false, fromA, now: now) }
                if disturbed || !(a.present && b.present) { lastProgress = t }
                if t - lastProgress > scenario.deadlockAfter {
                    fail("no block completed for \(scenario.deadlockAfter) ticks (rounds \(a.exchange?.round ?? 0), \(b.exchange?.round ?? 0))")
                    lastProgress = t
                }
            }
            // (a), at the end: what one side may send with, the other holds.
            for first in [true, false] {
                let me = first ? a : b, peer = first ? b : a
                for index in me.usable {
                    guard let mine = me.storage[index] else { continue }
                    if peer.storage[index] != mine { fail("\(me.name): send-usable \(index) but the peer's copy is gone or differs") }
                }
                // (c): one content per index, ever.
                for (index, contents) in me.written where Set(contents).count > 1 { fail("\(me.name): index \(index) written twice") }
            }
            result.usable = (a.usable.count, b.usable.count)
            result.both = a.usable.intersection(b.usable).count
            let fresh = Set(a.written.keys).union(b.written.keys).filter { Int($0) >= max(scenario.before.a, scenario.before.b) }
            result.storedOnly = fresh.subtracting(a.usable).subtracting(b.usable).count
            result.endRound = max(a.exchange?.round ?? 0, b.exchange?.round ?? 0)
            return result
        }
    }

    struct Summary {
        var runs = 0, usableA = 0, usableB = 0, both = 0, storedOnly = 0, taints = 0, ticks = 0, longestWait = 0
        /// Ticks per block that both phones may send with.
        var ticksPerBlock: Double { Double(ticks) / Double(max(1, both)) }
    }

    @discardableResult
    func campaign(_ name: String, _ scenario: Scenario, runs: Int = 200, probabilities: [Double]? = nil,
                  file: StaticString = #filePath, line: UInt = #line) -> Summary {
        var summary = Summary()
        for seed in 0 ..< runs {
            var scenario = scenario
            if let probabilities { scenario.p = probabilities[seed % probabilities.count] }
            var simulation = Simulation(seed: UInt64(seed), scenario: scenario)
            let result = simulation.run()
            XCTAssertTrue(result.violations.isEmpty, "\(name), seed \(seed), p \(scenario.p): \(result.violations.joined(separator: " | "))",
                          file: file, line: line)
            summary.runs += 1
            summary.usableA += result.usable.a
            summary.usableB += result.usable.b
            summary.both += result.both
            summary.storedOnly += result.storedOnly
            summary.taints += result.taints
            summary.ticks += scenario.ticks
            summary.longestWait = max(summary.longestWait, result.longestWait)
        }
        return summary
    }

    static let mixed = [0.5, 0.8, 0.95]

    // MARK: Clean runs, and the rate

    func testCleanRunsAndTicksPerBlock() {
        var lines: [String] = []
        var measured: [Double: Double] = [:]
        for p in [0.95, 0.9, 0.8, 0.6, 0.5] {
            let s = campaign("clean", Scenario(p: p), runs: p == 0.9 || p == 0.6 ? 60 : 200)
            measured[p] = s.ticksPerBlock
            XCTAssertGreaterThan(s.both, 0)
            lines.append(String(format: "p %.2f: %.1f ticks = %.1f s per block (%.1f blocks per run usable on both sides, "
                                    + "%.2f stored but unconfirmed, %.2f taints per run, longest wait %d ticks)", p, s.ticksPerBlock, s.ticksPerBlock / 4,
                                Double(s.both) / Double(s.runs), Double(s.storedOnly) / Double(s.runs), Double(s.taints) / Double(s.runs),
                                s.longestWait))
        }
        print("OrbitPadExchange, simulated rate:\n  " + lines.joined(separator: "\n  "))
        // §5.4 gives 6.4 s at 95 % and 7.9 s at 80 %. Loose bounds: this guards the protocol
        // against getting slower, it does not time phones.
        XCTAssertLessThan(measured[0.95] ?? 99, 30)
        XCTAssertLessThan(measured[0.8] ?? 99, 40)
        XCTAssertGreaterThan(measured[0.95] ?? 0, 21, "16 DATA and 4 STATUS frames each way is the least a block can take")
    }

    func testAPerfectChannelMakesABlockEveryTwentyOneSlots() {
        let s = campaign("perfect", Scenario(p: 1, ticks: 400), runs: 5)
        XCTAssertEqual(s.taints, 0)
        XCTAssertLessThanOrEqual(s.storedOnly, 5, "only the last block of a run can be left unconfirmed")
        XCTAssertLessThanOrEqual(s.longestWait, 21)
        XCTAssertLessThanOrEqual(s.ticksPerBlock, 22)
        print(String(format: "OrbitPadExchange, perfect channel: %.1f ticks per block", s.ticksPerBlock))
    }

    // MARK: The review's scenarios

    func testDifferentStartRoundsAndOneSideLate() {
        campaign("different starts", Scenario(before: (3, 5), bEntersAt: 37), probabilities: Self.mixed)
        campaign("different starts", Scenario(before: (6, 0), bEntersAt: 11), runs: 60, probabilities: Self.mixed)
        campaign("different starts", Scenario(before: (0, 7), bEntersAt: 90), runs: 60, probabilities: Self.mixed)
    }

    func testEntropyStallOnOneSide() {
        let s = campaign("entropy stall", Scenario(stallA: 100 ..< 300), probabilities: Self.mixed)
        XCTAssertGreaterThan(s.both, 200, "the other side waits and both resume")
    }

    func testTaintAtArbitraryTicks() {
        let s = campaign("taint", Scenario(taint: 1.0 / 100), probabilities: Self.mixed)
        XCTAssertGreaterThan(s.taints, 400)
        XCTAssertGreaterThan(s.both, 200)
    }

    func testOneSideLeavingAtAnArbitraryTick() {
        campaign("leaves", Scenario(bLeaves: true), probabilities: Self.mixed)
    }

    func testOneSideReplacedByAFreshExchangeMidRound() {
        let s = campaign("one replaced", Scenario(replaceOne: 1.0 / 120), probabilities: Self.mixed)
        XCTAssertGreaterThan(s.both, 200)
    }

    func testBothReplaced() {
        let s = campaign("both replaced", Scenario(replaceBoth: 1.0 / 120), probabilities: Self.mixed)
        XCTAssertGreaterThan(s.both, 200)
    }

    func testWriteFailureOnStore() {
        let s = campaign("write failure", Scenario(writeFailure: 0.2), probabilities: Self.mixed)
        XCTAssertGreaterThan(s.both, 200)
    }

    func testSlowWritesWithEverythingElseGoingWrong() {
        campaign("slow writes", Scenario(writeDelay: 3), runs: 100, probabilities: Self.mixed)
        campaign("everything", Scenario(before: (2, 4), bEntersAt: 5, stallA: 200 ..< 260, taint: 1.0 / 150, replaceOne: 1.0 / 200,
                                        replaceBoth: 1.0 / 300, writeFailure: 0.1, writeDelay: 2), probabilities: Self.mixed)
    }

    /// The harness itself must be able to see a broken protocol: a peer that shows a digest of a
    /// block it never stored is caught by (a).
    func testTheSimulatorCatchesAPhoneThatShowsADigestBeforeStoring() {
        var sim = Simulation(seed: 1, scenario: Scenario(p: 1, ticks: 1))
        sim.open(false)
        guard let stored = OrbitPadExchangeTests.untilStore() else { return }
        sim.a.exchange = stored.x
        sim.a.storage[0] = stored.block
        sim.a.exchange?.stored(index: 0, ok: true)
        // B holds nothing, yet a STATUS under its session byte names the right digest.
        let lie = OrbitPadExchangeTests.status(low: false, round: 0, digest: OrbitPadExchangeTests.digest(0, stored.block))
        sim.read(true, lie, now: stored.now)
        XCTAssertEqual(sim.result.violations.count, 1)
        XCTAssertTrue(sim.result.violations.first?.contains("the peer holds none") ?? false)
    }
}
