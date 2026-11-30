import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import EPTTCore

/// The entropy pool of PADLINK.md §4, fed with synthetic cameras and motion sensors. The numbers
/// here say what the credit rule does with a given picture. They say nothing about how random a
/// real camera is: that is §11's open measurement.
final class PadEntropyPoolTests: XCTestCase {
    static let seed = Data((0 ..< 64).map { UInt8($0 &* 3 &+ 1) })

    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 11
        }
        /// −1, 0 or 1, equally likely.
        mutating func step() -> Int { Int(next() % 3) - 1 }
        mutating func unit() -> Double { Double(next()) / Double(1 << 53) }
    }

    /// A `width × height` luma plane from a function of (x, y).
    static func picture(_ width: Int = 640, _ height: Int = 480, _ value: (Int, Int) -> Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0 ..< height { for x in 0 ..< width { out[y * width + x] = UInt8(max(0, min(255, value(x, y)))) } }
        return out
    }

    @discardableResult
    static func feed(_ pool: inout PadEntropyPool, _ luma: [UInt8], width: Int = 640, height: Int = 480,
                     bytesPerRow: Int? = nil, chroma: [UInt8]? = nil, frame: Double = 0, callback: UInt64 = 0) -> Int {
        luma.withUnsafeBytes { lumaBytes in
            if let chroma {
                return chroma.withUnsafeBytes {
                    pool.mixCamera(luma: lumaBytes, width: width, height: height, bytesPerRow: bytesPerRow ?? width,
                                   chroma: $0, timestamps: (frame, callback))
                }
            }
            return pool.mixCamera(luma: lumaBytes, width: width, height: height, bytesPerRow: bytesPerRow ?? width,
                                  chroma: nil, timestamps: (frame, callback))
        }
    }

    /// A flat grey wall seen by a sensor whose every pixel wobbles by one step: all pairs are
    /// eligible and about three in four move against each other.
    static func noisyWall(_ generator: inout Generator, width: Int = 640, height: Int = 480) -> [UInt8] {
        var out = [UInt8](repeating: 127, count: width * height)
        out.withUnsafeMutableBufferPointer { pixels in
            for i in pixels.indices { pixels[i] += UInt8(generator.next() % 3) }
        }
        return out
    }

    /// One lively motion sample pair: six axes that all keep changing.
    static func shake(_ pool: inout PadEntropyPool, _ generator: inout Generator, _ t: Double) {
        pool.mixMotion(accelerometer: (generator.unit(), generator.unit(), generator.unit()),
                       gyroscope: (generator.unit(), generator.unit(), generator.unit()), timestamp: t)
    }

    func pool(_ seed: Data = PadEntropyPoolTests.seed) -> PadEntropyPool { PadEntropyPool(seed: seed)! }

    // MARK: Seed

    func testSeedMustBe64Bytes() {
        XCTAssertNil(PadEntropyPool(seed: Data()))
        XCTAssertNil(PadEntropyPool(seed: Data(count: 63)))
        XCTAssertNil(PadEntropyPool(seed: Data(count: 65)))
        XCTAssertNotNil(PadEntropyPool(seed: Data(count: 64)))
    }

    func testAFreshPoolHasNothingToGive() {
        var p = pool()
        XCTAssertNil(p.take(1))
        XCTAssertNil(p.take(32))
        XCTAssertEqual(p.stats, PadEntropyPool.Stats())
    }

    // MARK: Camera credit

    func testIdenticalFramesCreditNothing() {
        var p = pool(), g = Generator(state: 1)
        let frame = Self.noisyWall(&g)
        XCTAssertEqual(Self.feed(&p, frame), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .noPrevious)
        for _ in 0 ..< 20 { XCTAssertEqual(Self.feed(&p, frame), 0) }
        XCTAssertEqual(p.stats.lastUnhealthy, .identical)
        XCTAssertEqual(p.stats.framesSeen, 21)
        XCTAssertEqual(p.stats.framesHealthy, 0)
        XCTAssertEqual(p.stats.credit, 0)
        XCTAssertNil(p.take(1), "a camera that delivers identical frames yields no pad")
    }

    func testNoCameraFramesAndAStillPhoneYieldNothing() {
        var p = pool()
        for i in 0 ..< 2000 { p.mixMotion(accelerometer: (0, 0, -1), gyroscope: (0, 0, 0), timestamp: Double(i) / 100) }
        XCTAssertEqual(p.stats.motionSamples, 2000)
        XCTAssertEqual(p.stats.motionHealthy, 0)
        XCTAssertEqual(p.stats.credit, 0)
        XCTAssertNil(p.take(1))
    }

    func testANoisyFrameIsCreditedAndCappedAt64Bits() {
        var p = pool(), g = Generator(state: 2)
        Self.feed(&p, Self.noisyWall(&g))
        let bits = Self.feed(&p, Self.noisyWall(&g))
        XCTAssertEqual(bits, 64, "n = \(p.stats.lastPairs), f = \(p.stats.lastFraction)")
        XCTAssertEqual(p.stats.lastPairs, 159 * 120, "every horizontally adjacent pair of the 160 × 120 grid")
        XCTAssertEqual(p.stats.lastFraction, 1 - 19.0 / 81, accuracy: 0.03, "four independent steps cancel 19 times in 81")
        XCTAssertEqual(p.stats.framesHealthy, 1)
        XCTAssertEqual(p.stats.credit, 64)
        XCTAssertEqual(p.stats.lastUnhealthy, .noPrevious, "the last unhealthy frame is still the first one")
    }

    func testASmallNoisyFrameIsCreditedByTheFormula() {
        // 320 × 240: an 80 × 60 grid, 79 × 60 = 4740 pairs, and the estimate stays under the cap.
        var p = pool(), g = Generator(state: 3)
        Self.feed(&p, Self.noisyWall(&g, width: 320, height: 240), width: 320, height: 240)
        let bits = Self.feed(&p, Self.noisyWall(&g, width: 320, height: 240), width: 320, height: 240)
        let n = p.stats.lastPairs, f = p.stats.lastFraction
        XCTAssertEqual(n, 4740)
        XCTAssertEqual(bits, Int((Double(n) * -log2(max(f, 1 - f)) / 32).rounded(.down)))
        XCTAssertGreaterThan(bits, 40)
        XCTAssertLessThan(bits, 64)
    }

    func testAStaticPictureWithSmallNoiseIsCreditedAtMost64BitsAFrame() {
        // Broad flat patches of different greys; one pixel in ten wobbles by one step.
        var g = Generator(state: 4)
        func frame() -> [UInt8] {
            Self.picture { x, y in
                let base = 60 + 30 * ((x / 80 + y / 80) % 5)
                return g.next() % 10 == 0 ? base + g.step() : base
            }
        }
        var p = pool()
        Self.feed(&p, frame())
        var total = 0
        for _ in 0 ..< 10 {
            let bits = Self.feed(&p, frame())
            XCTAssertGreaterThan(bits, 0, "f = \(p.stats.lastFraction)")
            XCTAssertLessThanOrEqual(bits, 64)
            total += bits
        }
        XCTAssertEqual(p.stats.framesHealthy, 10)
        XCTAssertLessThanOrEqual(total, 640)
        XCTAssertEqual(p.stats.cameraBits, total)
    }

    /// What the first draft of §4 would have credited (every changed mid-range sample of a
    /// 2 × 2 grid a coin, divided by 32, capped at 512): the "naive count".
    static func naiveCredit(_ previous: [UInt8], _ current: [UInt8], width: Int = 640, height: Int = 480) -> Double {
        var mid = 0, changed = 0
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let a = previous[y * width + x], b = current[y * width + x]
                guard (24 ... 232).contains(a), (24 ... 232).contains(b) else { continue }
                mid += 1
                if a != b { changed += 1 }
            }
        }
        let q = Double(changed) / Double(max(1, mid))
        guard mid >= 8000, q >= 0.05, q <= 0.98 else { return 0 }
        return min(512, Double(mid) * -log2(max(q, 1 - q)) / 32)
    }

    /// A picture with no noise at all that moves: a gradient sliding one pixel a frame. Nothing
    /// in it is random, and the statistic still credits it (the design review showed no simple
    /// online statistic can tell this from noise). What bounds the damage is the 64-bit cap:
    /// the frame gets an eighth of the naive count or less.
    func testANoiseFreeMovingPictureIsCreditedFarLessThanTheNaiveCount() {
        var measured: [String] = []
        for (name, slope) in [("steep", 208.0 / 640), ("gentle", 0.05), ("faint", 0.012)] {
            func frame(_ shift: Int) -> [UInt8] { Self.picture { x, _ in 24 + Int((Double(x + shift) * slope).rounded(.down)) } }
            var p = pool()
            var previous = frame(0)
            Self.feed(&p, previous)
            var ours = 0, naive = 0.0, uncapped = 0.0
            let frames = 30
            for shift in 1 ... frames {
                let current = frame(shift)
                let bits = Self.feed(&p, current)
                XCTAssertLessThanOrEqual(bits, 64)
                ours += bits
                naive += Self.naiveCredit(previous, current)
                let n = Double(p.stats.lastPairs), f = p.stats.lastFraction
                if f > 0, f < 1 { uncapped += n * -log2(max(f, 1 - f)) / 32 }
                previous = current
            }
            measured.append("\(name) gradient: \(ours / frames) bits/frame credited (statistic alone "
                + "\(Int(uncapped) / frames), naive \(Int(naive) / frames)), n \(p.stats.lastPairs), "
                + "f \(String(format: "%.3f", p.stats.lastFraction))")
            XCTAssertLessThanOrEqual(ours, 64 * frames)
            if name == "steep" {
                XCTAssertGreaterThanOrEqual(naive, 500 * Double(frames), "the naive count gives this picture nearly everything")
                XCTAssertLessThanOrEqual(Double(ours) * 8, naive)
            }
        }
        print("PadEntropyPool, noise-free moving picture: " + measured.joined(separator: "; "))
    }

    func testAPictureThatMovesAsAWholeEarnsNothing() {
        // The same step on every sample (an exposure change): e = 0 everywhere.
        var p = pool()
        Self.feed(&p, Self.picture { x, y in 100 + (x / 160) * 4 + (y / 160) * 4 })
        XCTAssertEqual(Self.feed(&p, Self.picture { x, y in 101 + (x / 160) * 4 + (y / 160) * 4 }), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .still)
        XCTAssertEqual(p.stats.lastFraction, 0)
    }

    func testUnhealthyFramesAndTheirReasons() {
        var g = Generator(state: 5)
        // Clipped: a bright disc on a black screen has no mid-range pairs.
        var p = pool()
        Self.feed(&p, Self.picture { x, _ in x < 320 ? 4 : 250 })
        XCTAssertEqual(Self.feed(&p, Self.picture { x, _ in x < 321 ? 4 : 250 }), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .fewPairs)
        // Everything changes by more than noise: pairs fail the "moved at most 4" test.
        p = pool()
        Self.feed(&p, Self.picture { _, _ in 60 + Int(g.next() % 120) })
        XCTAssertEqual(Self.feed(&p, Self.picture { _, _ in 60 + Int(g.next() % 120) }), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .fewPairs)
        // Flat and quiet, but every pair moves against itself (independent noise inside the
        // eligible range cannot do this: it stays under 87 %): over 90 %.
        p = pool()
        Self.feed(&p, Self.picture { _, _ in 128 })
        XCTAssertEqual(Self.feed(&p, Self.picture { x, _ in 128 + (x / 4) % 2 }), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .busy, "f = \(p.stats.lastFraction)")
        XCTAssertEqual(p.stats.lastFraction, 1)
        // The widest noise that stays eligible (five values) is still healthy.
        p = pool()
        Self.feed(&p, Self.picture { _, _ in 128 + Int(g.next() % 5) - 2 })
        XCTAssertEqual(Self.feed(&p, Self.picture { _, _ in 128 + Int(g.next() % 5) - 2 }), 64)
        XCTAssertEqual(p.stats.lastFraction, 1 - 85.0 / 625, accuracy: 0.02)
        p = pool()
        // Flat and almost perfectly quiet: under 2 %.
        p = pool()
        Self.feed(&p, Self.picture { _, _ in 128 })
        XCTAssertEqual(Self.feed(&p, Self.picture { x, y in x % 400 == 0 && y % 4 == 0 ? 129 : 128 }), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .still, "f = \(p.stats.lastFraction)")
        XCTAssertEqual(p.stats.framesHealthy, 0)
        // Just over 2 %: healthy.
        p = pool()
        Self.feed(&p, Self.picture { _, _ in 128 })
        XCTAssertGreaterThan(Self.feed(&p, Self.picture { x, y in x % 240 == 0 && y % 4 == 0 ? 129 : 128 }), 0)
        XCTAssertGreaterThan(p.stats.lastFraction, 0.02)
        XCTAssertLessThan(p.stats.lastFraction, 0.035)
    }

    /// `n ≥ 2000` and `0.02 ≤ f ≤ 0.90`, each exactly at its limit and one step outside.
    func testHealthLimitsAreInclusive() {
        // 204 × 160: a 51 × 40 grid, 50 × 40 = 2000 pairs. Moving the first sample of a row
        // moves one pair.
        func credit(movedRows: Int, clipped: Bool) -> (bits: Int, stats: PadEntropyPool.Stats) {
            var p = pool()
            Self.feed(&p, Self.picture(204, 160) { _, _ in 128 }, width: 204, height: 160)
            let bits = Self.feed(&p, Self.picture(204, 160) { x, y in
                if clipped, x == 200, y == 156 { return 250 }
                return x == 0 && y % 4 == 0 && y / 4 < movedRows ? 129 : 128
            }, width: 204, height: 160)
            return (bits, p.stats)
        }
        let least = credit(movedRows: 40, clipped: false)
        XCTAssertEqual(least.stats.lastPairs, 2000)
        XCTAssertEqual(least.stats.lastFraction, 0.02)
        XCTAssertEqual(least.bits, 1, "⌊2000 · −log2(0.98) / 32⌋")
        XCTAssertEqual(least.stats.framesHealthy, 1)
        let still = credit(movedRows: 39, clipped: false)
        XCTAssertEqual(still.bits, 0)
        XCTAssertEqual(still.stats.lastUnhealthy, .still)
        let few = credit(movedRows: 40, clipped: true)
        XCTAssertEqual(few.stats.lastPairs, 1999)
        XCTAssertEqual(few.bits, 0)
        XCTAssertEqual(few.stats.lastUnhealthy, .fewPairs)

        // 640 × 480: 120 grid rows of 159 pairs. Every pair of a row moves where the row alternates.
        func busy(rows: Int, of period: Int) -> (bits: Int, stats: PadEntropyPool.Stats) {
            var p = pool()
            Self.feed(&p, Self.picture { _, _ in 128 })
            let bits = Self.feed(&p, Self.picture { x, y in (y / 4) % period < rows ? 128 + (x / 4) % 2 : 128 })
            return (bits, p.stats)
        }
        let most = busy(rows: 9, of: 10)
        XCTAssertEqual(most.stats.lastFraction, 0.9)
        XCTAssertEqual(most.bits, 64)
        let over = busy(rows: 19, of: 20)
        XCTAssertEqual(over.stats.lastFraction, 0.95)
        XCTAssertEqual(over.bits, 0)
        XCTAssertEqual(over.stats.lastUnhealthy, .busy)
        XCTAssertEqual(busy(rows: 7, of: 8).bits, 64)
    }

    func testEligibilityLimitsAreInclusive() {
        // 24 and 232 are in; 23 and 233 are out. A difference of 4 is in; 5 is out.
        func count(_ a: UInt8, _ b: UInt8, _ a0: UInt8, _ b0: UInt8) -> Int {
            PadEntropyPool.statistic(current: [a, b], previous: [a0, b0], width: 2, height: 1).pairs
        }
        XCTAssertEqual(count(24, 24, 24, 24), 1)
        XCTAssertEqual(count(232, 232, 232, 232), 1)
        XCTAssertEqual(count(23, 24, 24, 24), 0)
        XCTAssertEqual(count(24, 24, 24, 23), 0)
        XCTAssertEqual(count(233, 232, 232, 232), 0)
        XCTAssertEqual(count(100, 104, 100, 104), 1)
        XCTAssertEqual(count(100, 105, 100, 104), 0, "|a − b| in this frame")
        XCTAssertEqual(count(100, 104, 100, 105), 0, "|a′ − b′| in the previous frame")
        XCTAssertEqual(count(104, 104, 100, 104), 1)
        XCTAssertEqual(count(105, 104, 100, 104), 0, "|a′ − a|")
        XCTAssertEqual(count(104, 105, 104, 100), 0, "|b′ − b|")
        // e = (a′ − a) − (b′ − b): a common step is not counted, a relative one is.
        XCTAssertEqual(PadEntropyPool.statistic(current: [101, 101], previous: [100, 100], width: 2, height: 1).moved, 0)
        XCTAssertEqual(PadEntropyPool.statistic(current: [101, 100], previous: [100, 100], width: 2, height: 1).moved, 1)
        // Pairs are horizontal only, and overlap: 3 samples in a row are 2 pairs; rows do not pair.
        XCTAssertEqual(PadEntropyPool.statistic(current: [100, 100, 100, 100, 100, 100],
                                                previous: [100, 100, 100, 100, 100, 100], width: 3, height: 2).pairs, 4)
    }

    func testTheGridIsEveryFourthPixelOfEveryFourthRowWhateverTheRowLength() {
        let width = 13, height = 9
        var packed = [UInt8](), padded = [UInt8]()
        for y in 0 ..< height {
            let row = (0 ..< width).map { UInt8(y * 16 + $0) }
            packed += row
            padded += row + [0xEE, 0xEE, 0xEE]
        }
        let a = packed.withUnsafeBytes { PadEntropyPool.subsample($0, width: width, height: height, bytesPerRow: width) }
        let b = padded.withUnsafeBytes { PadEntropyPool.subsample($0, width: width, height: height, bytesPerRow: width + 3) }
        XCTAssertEqual(a?.width, 4)
        XCTAssertEqual(a?.height, 3)
        XCTAssertEqual(a?.samples, [0, 4, 8, 12, 64, 68, 72, 76, 128, 132, 136, 140])
        XCTAssertEqual(b?.samples, a?.samples)
    }

    func testFramesThatDoNotFitTheirNumbersAreMixedButNeverReadOutOfBounds() {
        var p = pool(), g = Generator(state: 6)
        let frame = Self.noisyWall(&g)
        let cases: [(Int, Int, Int)] = [(0, 480, 640), (640, 0, 640), (-1, 480, 640), (640, -4, 640), (640, 480, 639),
                                        (640, 481, 640), (641, 480, 641), (640, 480, 641), (Int.max, Int.max, Int.max),
                                        (4, Int.max / 2, Int.max / 2)]
        for (width, height, bytesPerRow) in cases {
            XCTAssertEqual(Self.feed(&p, frame, width: width, height: height, bytesPerRow: bytesPerRow), 0)
            XCTAssertEqual(p.stats.lastUnhealthy, .geometry, "\(width) × \(height), row \(bytesPerRow)")
        }
        XCTAssertEqual(p.stats.framesSeen, cases.count)
        // A bad frame is no reference: the next good one has nothing to compare with.
        XCTAssertEqual(Self.feed(&p, Self.noisyWall(&g)), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .noPrevious)
        XCTAssertEqual(Self.feed(&p, Self.noisyWall(&g)), 64)
        // A change of size is no reference either.
        XCTAssertEqual(Self.feed(&p, Self.noisyWall(&g, width: 320, height: 240), width: 320, height: 240), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .noPrevious)
        // An empty buffer.
        XCTAssertEqual(Self.feed(&p, [], width: 0, height: 0), 0)
        XCTAssertEqual(p.stats.lastUnhealthy, .geometry)
    }

    // MARK: Motion credit

    func testMotionIsCreditedThreeBitsAPairOnlyWhileAllSixAxesAreLively() {
        var p = pool(), g = Generator(state: 7)
        // Seven samples cannot show eight values.
        for i in 0 ..< 7 { Self.shake(&p, &g, Double(i) / 100) }
        XCTAssertEqual(p.stats.credit, 0)
        Self.shake(&p, &g, 0.07)
        XCTAssertEqual(p.stats.credit, 3)
        XCTAssertEqual(p.stats.motionHealthy, 1)
        for i in 8 ..< 50 { Self.shake(&p, &g, Double(i) / 100) }
        XCTAssertEqual(p.stats.credit, 3 * 43)

        // One axis sticks: no credit once its last 50 samples hold fewer than 8 values, however
        // lively the other five are. (Each axis in turn.)
        for stuck in 0 ..< 6 {
            var q = pool()
            for i in 0 ..< 60 { Self.shake(&q, &g, Double(i) / 100) }
            let before = q.stats.motionHealthy
            XCTAssertEqual(before, 53)
            var credited = 0
            for i in 0 ..< 200 {
                var v = (0 ..< 6).map { _ in g.unit() }
                v[stuck] = 0.25
                let healthyBefore = q.stats.motionHealthy
                q.mixMotion(accelerometer: (v[0], v[1], v[2]), gyroscope: (v[3], v[4], v[5]), timestamp: Double(i))
                if q.stats.motionHealthy > healthyBefore { credited += 1 }
            }
            // The stuck value pushes out the old ones: after 43 samples 7 old values and it are
            // left (8 distinct), after 44 only 7.
            XCTAssertEqual(credited, 43, "axis \(stuck)")
        }
    }

    func testMotionWithFewDistinctValuesOrBrokenNumbersEarnsNothing() {
        var p = pool()
        // Seven values on every axis, cycling: never eight.
        for i in 0 ..< 500 {
            let v = Double(i % 7)
            p.mixMotion(accelerometer: (v, v, v), gyroscope: (v, v, v), timestamp: Double(i))
        }
        XCTAssertEqual(p.stats.motionHealthy, 0)
        // Eight values: credited.
        for i in 0 ..< 100 {
            let v = Double(i % 8)
            p.mixMotion(accelerometer: (v, v, v), gyroscope: (v, v, v), timestamp: Double(i))
        }
        XCTAssertGreaterThan(p.stats.motionHealthy, 0)
        // A sensor that reports something that is not a number is broken, lively or not.
        var q = pool(), g = Generator(state: 8)
        for i in 0 ..< 60 { Self.shake(&q, &g, Double(i)) }
        let healthy = q.stats.motionHealthy
        for bad in [Double.nan, .infinity, -.infinity] {
            q.mixMotion(accelerometer: (g.unit(), bad, g.unit()), gyroscope: (g.unit(), g.unit(), g.unit()), timestamp: 1)
            q.mixMotion(accelerometer: (g.unit(), g.unit(), g.unit()), gyroscope: (g.unit(), g.unit(), bad), timestamp: 1)
        }
        XCTAssertEqual(q.stats.motionHealthy, healthy)
    }

    // MARK: Release

    func testAnOutputNeeds512NewlyCreditedBitsEveryTime() {
        var p = pool(), g = Generator(state: 9)
        for i in 0 ..< 7 { Self.shake(&p, &g, Double(i)) }       // warm-up, uncredited
        // 170 pairs are 510 bits: nothing. The 171st saturates at 512 (one bit is dropped) and
        // releases one output; the next output needs 171 more, not 170.
        var pairs = 0
        for expected in 1 ... 5 {
            for _ in 0 ..< 170 {
                Self.shake(&p, &g, 0)
                pairs += 1
                XCTAssertEqual(p.stats.outputsReleased, expected - 1, "after \(pairs) credited pairs")
                XCTAssertLessThanOrEqual(p.stats.credit, 512)
            }
            XCTAssertEqual(p.stats.credit, 510)
            XCTAssertEqual(p.stats.buffered, 32 * (expected - 1))
            Self.shake(&p, &g, 0)
            pairs += 1
            XCTAssertEqual(p.stats.outputsReleased, expected)
            XCTAssertEqual(p.stats.credit, 0, "an output spends all the credit")
            XCTAssertEqual(p.stats.buffered, 32 * expected)
        }
        XCTAssertEqual(p.stats.motionHealthy, pairs)
    }

    func testCreditNeverExceeds512AndAFullBufferReleasesNothing() {
        var p = pool(), g = Generator(state: 10)
        Self.feed(&p, Self.noisyWall(&g, width: 320, height: 240), width: 320, height: 240)
        var credited = 0
        // Enough for far more than the buffer holds.
        for _ in 0 ..< 400 {
            credited += Self.feed(&p, Self.noisyWall(&g, width: 320, height: 240), width: 320, height: 240)
            XCTAssertLessThanOrEqual(p.stats.credit, 512)
            XCTAssertLessThanOrEqual(p.stats.buffered, 768)
            XCTAssertLessThanOrEqual(p.stats.outputsReleased * 512, credited, "no output without 512 credited bits")
        }
        XCTAssertGreaterThan(credited, 30 * 512)
        XCTAssertEqual(p.stats.buffered, 768)
        XCTAssertEqual(p.stats.outputsReleased, 24, "768 bytes, and then the pool only mixes")
        XCTAssertEqual(p.stats.credit, 512, "saturated, waiting for room")
        XCTAssertNil(p.take(769))
        XCTAssertEqual(p.stats.buffered, 768)

        // Room for one contribution: the waiting credit becomes exactly one output, and the
        // next needs 512 fresh bits.
        XCTAssertEqual(p.take(384)?.count, 384)
        XCTAssertEqual(p.stats.outputsReleased, 25)
        XCTAssertEqual(p.stats.credit, 0)
        XCTAssertEqual(p.stats.buffered, 384 + 32)
        var fresh = 0
        while p.stats.outputsReleased == 25 {
            fresh += Self.feed(&p, Self.noisyWall(&g, width: 320, height: 240), width: 320, height: 240)
        }
        XCTAssertGreaterThanOrEqual(fresh, 512)
        XCTAssertEqual(p.stats.outputsReleased, 26)
    }

    func testTakeGivesExactlyWhatIsBufferedOrNothing() {
        var p = pool(), g = Generator(state: 11)
        for _ in 0 ..< 7 + 171 * 3 { Self.shake(&p, &g, 0) }
        XCTAssertEqual(p.stats.buffered, 96)
        XCTAssertNil(p.take(97), "taking nothing unless that many bytes are waiting")
        XCTAssertNil(p.take(0))
        XCTAssertNil(p.take(-1))
        XCTAssertNil(p.take(Int.max))
        XCTAssertEqual(p.stats.buffered, 96)
        let first = p.take(40), second = p.take(56)
        XCTAssertEqual(first?.count, 40)
        XCTAssertEqual(second?.count, 56)
        XCTAssertEqual(p.stats.buffered, 0)
        XCTAssertNil(p.take(1))
    }

    func testAContributionIsSystemBytesXorPoolBytesOrNothing() throws {
        var p = pool(), g = Generator(state: 17)
        let system = Data((0 ..< 384).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) })
        // Eleven outputs are 352 bytes: no contribution, and nothing is taken.
        for _ in 0 ..< 7 + 171 * 11 { Self.shake(&p, &g, 0) }
        XCTAssertEqual(p.stats.buffered, 352)
        XCTAssertNil(p.contribution(system: system), "never a contribution made of system bytes alone")
        XCTAssertEqual(p.stats.buffered, 352)
        for _ in 0 ..< 171 * 2 { Self.shake(&p, &g, 0) }
        XCTAssertEqual(p.stats.buffered, 416)
        // System bytes of the wrong length: nothing is taken either.
        for wrong in [0, 32, 383, 385] {
            XCTAssertNil(p.contribution(system: Data(count: wrong)))
            XCTAssertEqual(p.stats.buffered, 416)
        }
        var twin = p
        let expected = try XCTUnwrap(twin.take(384))
        let made = p.contribution(system: system)
        XCTAssertEqual(made?.count, 384)
        XCTAssertEqual(made, Data(zip(system, expected).map { $0 ^ $1 }))
        XCTAssertNotEqual(made, system)
        XCTAssertNotEqual(made, expected)
        XCTAssertEqual(p.stats.buffered, 32)
        XCTAssertNil(p.contribution(system: system), "and the same pool bytes are never used for a second one")
    }

    func testTakeNeverReturnsTheSameBytesTwice() {
        var p = pool(), g = Generator(state: 12)
        var seen = Set<Data>()
        for i in 0 ..< 7 + 171 * 60 {
            Self.shake(&p, &g, Double(i))
            while let out = p.take(32) {
                XCTAssertTrue(seen.insert(out).inserted)
                XCTAssertNotEqual(out, Data(count: 32))
            }
        }
        XCTAssertEqual(seen.count, 60)
        // Not even 8-byte pieces repeat (they would if two outputs came from one state).
        var pieces = Set<Data>()
        for out in seen { for k in stride(from: 0, to: 32, by: 8) { pieces.insert(out.subdata(in: k ..< k + 8)) } }
        XCTAssertEqual(pieces.count, 240)
    }

    // MARK: Mixing

    /// One run of a fixed mixture of camera and motion input; returns every output.
    func run(seed: Data, chroma: UInt8 = 9, callback: UInt64 = 77, extraStillFrame: Bool = false) -> Data {
        var p = pool(seed), g = Generator(state: 13)
        var out = Data()
        var last = Self.noisyWall(&g, width: 320, height: 240)
        Self.feed(&p, last, width: 320, height: 240)
        if extraStillFrame { Self.feed(&p, last, width: 320, height: 240) }     // identical: mixed, not credited
        for i in 0 ..< 60 {
            last = Self.noisyWall(&g, width: 320, height: 240)
            Self.feed(&p, last, width: 320, height: 240, chroma: [UInt8](repeating: chroma, count: 64),
                      frame: Double(i) / 30, callback: callback + UInt64(i))
            Self.shake(&p, &g, Double(i) / 100)
            while let bytes = p.take(32) { out.append(bytes) }
        }
        return out
    }

    func testTheSameSeedAndInputsGiveTheSameOutputs() {
        let a = run(seed: Self.seed), b = run(seed: Self.seed)
        XCTAssertGreaterThanOrEqual(a.count, 64)
        XCTAssertEqual(a, b)
    }

    func testDifferentSeedsGiveDifferentOutputs() {
        var other = Self.seed
        other[63] ^= 1
        let a = run(seed: Self.seed), b = run(seed: other)
        XCTAssertEqual(a.count, b.count)
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a.prefix(32), b.prefix(32))
    }

    func testEverythingIsMixedEvenWhatIsNotCredited() {
        let base = run(seed: Self.seed)
        XCTAssertNotEqual(run(seed: Self.seed, chroma: 10).prefix(32), base.prefix(32), "the chroma plane")
        XCTAssertNotEqual(run(seed: Self.seed, callback: 78).prefix(32), base.prefix(32), "the time of the callback")
        XCTAssertNotEqual(run(seed: Self.seed, extraStillFrame: true).prefix(32), base.prefix(32), "an uncredited frame")
        XCTAssertEqual(run(seed: Self.seed, extraStillFrame: true).count, base.count, "and it earned nothing")

        // Motion: each value and each timestamp, credited or not.
        func motion(_ change: Int?) -> Data? {
            var p = pool(), g = Generator(state: 18)
            for i in 0 ..< 7 + 171 {
                var v = (0 ..< 6).map { _ in g.unit() }, t = Double(i) / 100, gyro: Double? = Double(i) / 100 + 0.001
                if i == 3, let change {
                    if change < 6 { v[change] += 1 } else if change == 6 { t += 1 } else if change == 7 { gyro = 9 } else { gyro = nil }
                }
                p.mixMotion(accelerometer: (v[0], v[1], v[2]), gyroscope: (v[3], v[4], v[5]), timestamp: t, gyroscopeTimestamp: gyro)
            }
            return p.take(32)
        }
        let plain = motion(nil)
        XCTAssertNotNil(plain)
        for change in 0 ... 8 { XCTAssertNotEqual(motion(change), plain, "an uncredited sample's field \(change)") }
    }

    /// The formulas of §4, written out again with the hash directly:
    /// `state = SHA-512("NXTPTT pad mix" ‖ state ‖ source ‖ counter ‖ bytes)` and
    /// `out = SHA-512("NXTPTT pad out" ‖ state ‖ output counter)[0 ..< 32]`.
    func testMixAndOutputFormulas() {
        var p = pool(), g = Generator(state: 14)
        var state = Self.seed
        var outputs: [Data] = []
        for i in 0 ..< 7 + 171 * 2 {
            let v = (0 ..< 6).map { _ in g.unit() }, t = Double(i) / 100
            p.mixMotion(accelerometer: (v[0], v[1], v[2]), gyroscope: (v[3], v[4], v[5]), timestamp: t)
            var input = Data("NXTPTT pad mix".utf8) + state + Data([2]) + Data.be(UInt64(i))
            for value in v + [t] { input.append(Data.be(value.bitPattern)) }
            state = Data(SHA512.hash(data: input))
            if i == 6 + 171 || i == 6 + 342 {
                let out = Data(SHA512.hash(data: Data("NXTPTT pad out".utf8) + state + Data.be(UInt64(outputs.count))))
                outputs.append(out.prefix(32))
            }
        }
        XCTAssertEqual(p.take(32), outputs[0])
        XCTAssertEqual(p.take(32), outputs[1])
        XCTAssertNil(p.take(1))
    }

    // MARK: Hygiene

    func testWipeEndsThePool() {
        var p = pool(), g = Generator(state: 15)
        for _ in 0 ..< 7 + 171 * 2 { Self.shake(&p, &g, 0) }
        XCTAssertEqual(p.stats.buffered, 64)
        p.wipe()
        XCTAssertNil(p.take(32))
        XCTAssertEqual(p.stats.buffered, 0)
        XCTAssertEqual(p.stats.credit, 0)
        for _ in 0 ..< 400 { Self.shake(&p, &g, 0) }
        XCTAssertEqual(Self.feed(&p, Self.noisyWall(&g)), 0)
        XCTAssertEqual(Self.feed(&p, Self.noisyWall(&g)), 0)
        XCTAssertNil(p.take(1), "a wiped pool never releases from its zeroed state")
    }

    func testNothingSecretIsPrintedOrReflected() throws {
        var p = pool(), g = Generator(state: 16)
        for _ in 0 ..< 7 + 171 { Self.shake(&p, &g, 0) }
        var copy = p
        let output = try XCTUnwrap(copy.take(32))
        var text = "\(p) " + String(reflecting: p)
        dump(p, to: &text)
        XCTAssertEqual(Mirror(reflecting: p).children.map(\.label), ["stats"])
        for secret in [Self.seed.hex, output.hex, output.prefix(4).hex] { XCTAssertFalse(text.contains(secret)) }
        XCTAssertFalse(text.contains("state"))
        XCTAssertFalse(text.contains("buffer:"))
    }
}
