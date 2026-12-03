import XCTest
@testable import EPTTCore

/// The flashlight link against a simulated rear camera that sees the other phone's LED and the
/// reflection of its own, both switching with a lag.
final class BlinkLinkTests: XCTestCase {
    private func schedule(_ rounds: [[Bool]], start: Double) -> (Double) -> Bool {
        { t in
            var s = t - start
            guard s >= 0 else { return false }
            var i = 0
            while true {
                let round = rounds[i % rounds.count]
                let length = Double(round.count) * BlinkLink.symbolSeconds
                if s < length { return round[min(round.count - 1, Int(s / BlinkLink.symbolSeconds))] }
                s -= length
                i += 1
            }
        }
    }

    /// A profile from seeded bytes: the payload's bit pattern is part of what the link has to
    /// cope with, so it must be the same every run too (a fresh identity each time made this
    /// suite pass or fail by the luck of the draw).
    private func profile(seed: UInt64) -> Data {
        var rng = SplitMix64(seed: seed)
        func bytes(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }) }
        let identity = try! LocalIdentity(signingSeed: bytes(32), keyAgreementSeed: bytes(32))
        return LightProfile(identity: identity.publicIdentity, name: "", relayMailbox: bytes(16)).encoded
    }

    private func run(peer: [[Bool]], own: [[Bool]], seconds: Double, ownBrightness: Double, noise: Double) -> [BlinkLink.Receiver.Event] {
        let theirs = schedule(peer, start: 100.13), mine = schedule(own, start: 100.71)
        // The LED follows its switch 15 ms late, with a short ramp.
        func led(_ s: (Double) -> Bool, _ t: Double) -> Double {
            ((s(t - 0.015) ? 1 : 0) + (s(t - 0.023) ? 1 : 0)) / 2
        }
        var receiver = BlinkLink.Receiver(ownLight: mine)
        // Seeded: the same noise every run, so a pass or a failure means the same thing each time.
        var rng = SplitMix64(seed: 0x4E58_5450_5454)
        var events: [BlinkLink.Receiver.Event] = []
        var t = 100.0
        while t < 100 + seconds {
            var level = 0.0
            for k in 0..<4 {
                let tt = t + Double(k) / 4 / 120
                level += (30 + 120 * led(theirs, tt) + ownBrightness * led(mine, tt)) / 4
            }
            let u1 = Double.random(in: 1e-9...1, using: &rng), u2 = Double.random(in: 0...1, using: &rng)
            level += noise * (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
            events += receiver.add(time: t, level: Float(min(255, level)))
            t += 1 / 60 + Double.random(in: -0.001...0.001, using: &rng)
        }
        return events
    }

    func testReadsAProfileByFlashlight() {
        let theirs = profile(seed: 1), mine = profile(seed: 2)
        let events = run(peer: [BlinkLink.dataLoop(payload: theirs)], own: [BlinkLink.dataLoop(payload: mine)],
                         seconds: 100, ownBrightness: 80, noise: 3)
        XCTAssertTrue(events.contains(.payload(theirs)), "events: \(events)")
    }

    func testCancelsOwnReflectionBrighterThanTheirLight() {
        let theirs = profile(seed: 3), mine = profile(seed: 4)
        let events = run(peer: [BlinkLink.dataLoop(payload: theirs), BlinkLink.ackLoop(for: mine)],
                         own: [BlinkLink.dataLoop(payload: mine)], seconds: 100, ownBrightness: 140, noise: 5)
        XCTAssertTrue(events.contains(.payload(theirs)), "events: \(events)")
        XCTAssertTrue(events.contains(.ack(OpticalLink.ackValue(for: mine))), "events: \(events)")
    }
}

/// A small seeded generator (SplitMix64) for reproducible noise.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
