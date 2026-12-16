import XCTest
@testable import EPTTCore

/// Text and picture messages sent as bursts (PROTOCOL.md §7.1).
final class ContentBurstTests: XCTestCase {
    let alice = LocalIdentity.generate()
    let bob = LocalIdentity.generate()

    func testChunksRoundTripInAnyOrderWithCopies() throws {
        let picture = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let chunks = try XCTUnwrap(ContentBurst.chunks(picture, codec: .jpeg))
        XCTAssertEqual(chunks.count, (picture.count + ContentBurst.chunkBytes - 1) / ContentBurst.chunkBytes)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= ContentBurst.chunkBytes })
        var assembly = ContentAssembly(codec: .jpeg)
        for i in chunks.indices.reversed() { assembly.add(index: UInt32(i), frames: [chunks[i]]) }
        assembly.add(index: 0, frames: [chunks[0]])   // a copy changes nothing
        XCTAssertFalse(assembly.isComplete, "not complete before BURST_END says how many")
        assembly.end(frameCount: UInt32(chunks.count))
        XCTAssertTrue(assembly.isComplete)
        XCTAssertEqual(assembly.assembled(), picture)
    }

    func testEndBeforeChunksAndMissingChunk() throws {
        let text = Data(String(repeating: "héllo ", count: 300).utf8)
        let chunks = try XCTUnwrap(ContentBurst.chunks(text, codec: .text))
        XCTAssertGreaterThan(chunks.count, 1)
        var assembly = ContentAssembly(codec: .text)
        assembly.end(frameCount: UInt32(chunks.count))
        for i in chunks.indices.dropLast() { assembly.add(index: UInt32(i), frames: [chunks[i]]) }
        XCTAssertFalse(assembly.isComplete)
        XCTAssertNil(assembly.assembled())
        assembly.add(index: UInt32(chunks.count - 1), frames: [chunks.last!])
        XCTAssertEqual(assembly.assembled(), text)
    }

    func testRefusesWhatNoHonestSenderMakes() {
        XCTAssertNil(ContentBurst.chunks(Data(), codec: .text))
        XCTAssertNil(ContentBurst.chunks(Data(count: ContentBurst.maxTextBytes + 1), codec: .text))
        XCTAssertNil(ContentBurst.chunks(Data([0xff, 0xfe]), codec: .text), "not UTF-8")
        XCTAssertNil(ContentBurst.chunks(Data([1]), codec: .opus))

        var tooMany = ContentAssembly(codec: .text)
        tooMany.add(index: ContentBurst.maxChunks(for: .text), frames: [Data([1])])
        XCTAssertTrue(tooMany.isBroken)

        var oversized = ContentAssembly(codec: .jpeg)
        oversized.add(index: 0, frames: [Data(count: ContentBurst.chunkBytes + 1)])
        XCTAssertTrue(oversized.isBroken)

        var lying = ContentAssembly(codec: .jpeg)
        lying.add(index: 5, frames: [Data([1])])
        lying.end(frameCount: 3)   // a chunk beyond the end it claims
        XCTAssertTrue(lying.isBroken)

        var changed = ContentAssembly(codec: .jpeg)
        changed.end(frameCount: 3)
        changed.end(frameCount: 4)
        XCTAssertTrue(changed.isBroken)

        var audio = ContentAssembly(codec: .opus)
        audio.add(index: 0, frames: [Data([1])])
        audio.end(frameCount: 1)
        XCTAssertFalse(audio.isComplete)
    }

    func testContentCodecsSurviveTheSignedStart() throws {
        let channel = try Channel.direct(local: alice, peer: bob.publicIdentity, name: "Bob")
        for codec in [VoiceCodecID.text, .jpeg] {
            let burst = MessageID.random()
            let start = try BurstStart.signed(by: alice, channelID: channel.id, burstID: burst, timestamp: 1,
                                              ephemeralPublicKey: Data(count: 32), envelopes: [Data(count: 80)],
                                              codec: codec, sampleRate: 0, frameMilliseconds: 0)
            let decoded = try BurstStart(decoding: start.encoded)
            XCTAssertEqual(decoded.codec, codec)
            XCTAssertTrue(decoded.codec.isContent)
            XCTAssertTrue(decoded.verify(sender: alice.publicIdentity, channelID: channel.id, burstID: burst))
            // Someone holding the channel key can't turn a text into a picture or audio.
            var forged = decoded
            forged.codec = codec == .text ? .jpeg : .text
            XCTAssertFalse(forged.verify(sender: alice.publicIdentity, channelID: channel.id, burstID: burst))
        }
        XCTAssertFalse(VoiceCodecID.opus.isContent)
        XCTAssertFalse(VoiceCodecID.pcm16.isContent)
    }

    /// The delete timer and the keep flag ride in the signed start's sample_rate.
    func testOptionsAreSignedAndRoundTrip() throws {
        let channel = try Channel.direct(local: alice, peer: bob.publicIdentity, name: "Bob")
        let week = ContentOptions(lifetime: 604_800, keepable: true)
        XCTAssertEqual(ContentOptions(rawValue: week.rawValue), week)
        XCTAssertEqual(ContentOptions(rawValue: 0), ContentOptions())
        XCTAssertEqual(ContentOptions(lifetime: .max).lifetime, ContentOptions.maxLifetime)
        let burst = MessageID.random()
        let start = try BurstStart.signed(by: alice, channelID: channel.id, burstID: burst, timestamp: 1,
                                          ephemeralPublicKey: Data(count: 32), envelopes: [Data(count: 80)],
                                          codec: .text, sampleRate: week.rawValue, frameMilliseconds: 0)
        let decoded = try BurstStart(decoding: start.encoded)
        XCTAssertEqual(ContentOptions(rawValue: decoded.sampleRate), week)
        var forged = decoded
        forged.sampleRate = ContentOptions(lifetime: 604_800, keepable: false).rawValue
        XCTAssertFalse(forged.verify(sender: alice.publicIdentity, channelID: channel.id, burstID: burst),
                       "nobody else can turn the keep flag or the timer")
    }

    func testPurgeCommandIsContent() throws {
        XCTAssertTrue(VoiceCodecID.control.isContent)
        let chunks = try XCTUnwrap(ContentBurst.chunks(Data([ContentOptions.purgeCommand]), codec: .control))
        XCTAssertEqual(chunks.count, 1)
        XCTAssertNil(ContentBurst.chunks(Data(count: ContentBurst.maxControlBytes + 1), codec: .control))
    }

    func testHelloSaysItReceivesMessages() throws {
        let hello = Hello(name: "Bob", timestamp: 5, reachability: .init(),
                          flags: Hello.sendsReceipts | Hello.receivesMessages)
        let decoded = try Hello(decoding: hello.encoded)
        XCTAssertTrue(decoded.receivesMessages)
        XCTAssertFalse(try Hello(decoding: Hello(name: "Old", timestamp: 6, reachability: .init(),
                                                  flags: Hello.sendsReceipts).encoded).receivesMessages)

        var contact = Contact(card: try ContactCard(signing: bob, name: "Bob", timestamp: 1, reachability: .init()))
        XCTAssertNil(contact.receivesMessages)
        XCTAssertTrue(contact.apply(hello: decoded))
        XCTAssertEqual(contact.receivesMessages, true)
        XCTAssertTrue(contact.apply(hello: Hello(name: "Bob", timestamp: 7, reachability: .init())))
        XCTAssertEqual(contact.receivesMessages, false)
    }

    /// The whole path: sealed and opened by the same code that carries voice.
    func testTextGoesThroughTheVoicePipeline() throws {
        var a = try Channel.direct(local: alice, peer: bob.publicIdentity, name: "Bob")
        var b = try Channel.direct(local: bob, peer: alice.publicIdentity, name: "Alice")
        // Post-quantum session, as every burst needs.
        var sa = try XCTUnwrap(a.session), sb = try XCTUnwrap(b.session)
        let offer = try sa.offer()
        guard case .reply(let acceptData) = try sb.receive(offer: offer, channelID: b.id, localID: bob.id,
                                                          peerID: alice.id) else { return XCTFail("offer ignored") }
        XCTAssertTrue(try sa.receive(accept: PQAccept(decoding: acceptData), channelID: a.id, localID: alice.id,
                                     peerID: bob.id))
        sb.peerUsed(epoch: sa.sendEpoch)
        a.apply(session: sa)
        b.apply(session: sb)

        var bobKeys = OneTimeKeyStore()
        var bobContact = Contact(card: try ContactCard(signing: bob, name: "Bob", timestamp: 1, reachability: .init()))
        bobContact.add(oneTimeKeys: bobKeys.issue(to: alice.id))
        let key = try XCTUnwrap(bobContact.takeOneTimeKey())
        let target = try XCTUnwrap(SealTarget(identity: bob.publicIdentity, oneTimeKey: key, prekey: nil,
                                              epoch: a.session!.currentKeys))

        let text = Data("Meet at gate 4 🚪".utf8)
        let chunks = try XCTUnwrap(ContentBurst.chunks(text, codec: .text))
        let burst = try OutgoingBurst(identity: alice, channelID: a.id, timestamp: currentTimestamp(),
                                      targets: [target], codec: .text, sampleRate: 0, frameMilliseconds: 0)
        let builder = PacketBuilder(local: alice)
        let start = try builder.seal(.burstStart, plaintext: burst.start.encoded, keys: a.keys, messageID: burst.burstID)
        var packets = [start]
        for (i, chunk) in chunks.enumerated() {
            packets.append(try builder.sealBurst(.voice, plaintext: VoiceBody.encode([chunk]), keys: a.keys,
                                                 burstID: burst.burstID, burstKey: burst.burstKey, seq: UInt32(i)))
        }
        let end = BurstEnd(timestamp: currentTimestamp(), frameCount: UInt32(chunks.count))
        packets.append(try builder.sealBurst(.burstEnd, plaintext: end.encoded, keys: a.keys, burstID: burst.burstID,
                                             burstKey: burst.burstKey, seq: UInt32(chunks.count)))
        // Every chunk fits the largest shield bucket on the wire.
        for packet in packets.dropFirst().dropLast() {
            XCTAssertLessThanOrEqual(try PacketShield.shield(packet, keys: a.keys).count, 1_280)
        }

        let store = bobKeys
        let bobSide = b
        var processor = PacketProcessor(local: bob, agreement: bob.keyAgreement(prekeys: { PrekeyStore() },
                                                                                oneTimeKeys: { store }))
        let lookup: PairSecretLookup = { _, e in bobSide.session?.keys(forEpoch: e)?.burstSecret }
        var assembly: ContentAssembly?
        for packet in packets {
            let inbound = try processor.process(packet, channelLookup: { _ in bobSide },
                                                memberLookup: { _ in self.alice.publicIdentity }, pairSecret: lookup)
            switch inbound.message {
            case .burstStart(let s):
                XCTAssertEqual(inbound.openedKeyID, key.id)
                assembly = ContentAssembly(codec: s.codec)
            case .voice(let index, let frames): assembly?.add(index: index, frames: frames)
            case .burstEnd(let e): assembly?.end(frameCount: e.frameCount)
            default: XCTFail("unexpected \(inbound.message)")
            }
        }
        XCTAssertEqual(assembly?.assembled(), text)
    }

    func testBiggestPictureFitsOneRelayRecord() {
        // Every chunk of the largest picture, each in its shield bucket, plus the start and end.
        let chunks = Int(ContentBurst.maxChunks(for: .jpeg))
        let payload = 1 + (chunks + 4) * (2 + 1_280)
        XCTAssertLessThan(payload, Relay.maxPayloadBytes)
    }
}
