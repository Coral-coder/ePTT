import XCTest
@testable import EPTTCore

/// Review of the entropy pool (PADLINK.md §4) and of the pad frames (§5.1), independent of
/// `PadEntropyPoolTests` and `OrbitPadExchangeTests`: the credit of whole frames worked out again
/// from the specification's sentence, the release rule against a model that only counts, the
/// grid on buffers with no byte to spare, what the numbers shown to the user depend on, and
/// what the pool does with inputs that hold no randomness at all.
final class PadPoolReviewTests: XCTestCase {
    static let seed = Data((0 ..< 64).map { UInt8(truncatingIfNeeded: 201 &- $0 &* 5) })

    struct Dice {
        var s: UInt64
        mutating func next() -> UInt64 {
            s ^= s >> 12
            s ^= s << 25
            s ^= s >> 27
            return s &* 0x2545_F491_4F6C_DD1D
        }
    }

    /// A camera frame as the capture pipeline hands it over: `height` rows of `bytesPerRow`
    /// bytes, the first `width` of each are pixels.
    struct Picture {
        var width: Int, height: Int, bytesPerRow: Int
        var luma: [UInt8]

        /// `grid(gx, gy)` is the luma of pixel (4·gx, 4·gy). Every other byte, the pixels off
        /// the grid and the padding after each row, is noise from `dice`: none of it may count.
        init(width: Int, height: Int, bytesPerRow: Int? = nil, dice: inout Dice, grid: (Int, Int) -> Int) {
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow ?? width
            luma = (0 ..< self.bytesPerRow * height).map { _ in UInt8(truncatingIfNeeded: dice.next() >> 24) }
            for y in stride(from: 0, to: height, by: 4) {
                for x in stride(from: 0, to: width, by: 4) { luma[y * self.bytesPerRow + x] = UInt8(grid(x / 4, y / 4)) }
            }
        }
    }

    @discardableResult
    static func feed(_ pool: inout PadEntropyPool, _ p: Picture, time: Double = 0) -> Int {
        p.luma.withUnsafeBytes {
            pool.mixCamera(luma: $0, width: p.width, height: p.height, bytesPerRow: p.bytesPerRow, chroma: nil,
                           timestamps: (time, UInt64(time * 1000)))
        }
    }

    /// §4, "Camera", read off the page and applied to two whole frames: nothing of the pool's
    /// own code is used. Returns `n`, the pairs with `e ≠ 0`, and the credit.
    static func reference(_ now: Picture, previous: Picture) -> (pairs: Int, moved: Int, credit: Int) {
        var n = 0, moved = 0, differs = false
        for y in stride(from: 0, to: now.height, by: 4) {
            for x in stride(from: 0, to: now.width, by: 4) {
                let a = Int(now.luma[y * now.bytesPerRow + x]), a0 = Int(previous.luma[y * previous.bytesPerRow + x])
                if a != a0 { differs = true }
                guard x + 4 < now.width else { continue }
                let b = Int(now.luma[y * now.bytesPerRow + x + 4]), b0 = Int(previous.luma[y * previous.bytesPerRow + x + 4])
                guard [a, b, a0, b0].allSatisfy({ (24 ... 232).contains($0) }),
                      abs(a - b) <= 4, abs(a0 - b0) <= 4, abs(a0 - a) <= 4, abs(b0 - b) <= 4 else { continue }
                n += 1
                if (a0 - a) - (b0 - b) != 0 { moved += 1 }
            }
        }
        guard differs, n >= 2000, moved * 50 >= n, moved * 10 <= n * 9 else { return (n, moved, 0) }
        let f = Double(moved) / Double(n), larger = max(f, 1 - f)
        let bits = Double(n) * (-log(larger) / log(2.0)) / 32
        precondition(abs(bits - bits.rounded()) > 1e-6, "pick frames whose credit is not on a rounding edge")
        return (n, moved, min(64, Int(bits.rounded(.down))))
    }

    func fresh(_ seed: Data = PadPoolReviewTests.seed) -> PadEntropyPool { PadEntropyPool(seed: seed)! }

    // MARK: - The credit of three frames, worked out again

    /// Three frames whose `n`, `e ≠ 0` count and credit can be counted by hand; the hand
    /// figures, the reference above and the pool must agree.
    ///
    /// 1. 640 × 480, a flat wall at 100, then every fourth grid column one step brighter. A row
    ///    of 160 samples has 159 pairs; a pair moved if exactly one of its samples is in such a
    ///    column: left sample in column 0, 4, …, 156 (40) or right sample in column 4, …, 156
    ///    (39). n = 120 · 159 = 19 080, moved = 120 · 79 = 9 480, f = 0.497:
    ///    19 080 · 0.991 / 32 = 590 bits, capped at 64.
    /// 2. The same wall, every fortieth column brighter: 4 + 3 pairs a row, moved = 840,
    ///    f = 0.0440, −log2(0.9560) = 0.06496, 19 080 · 0.06496 / 32 = 38.7: 38 bits.
    /// 3. 322 × 203 in rows of 336 bytes (grid 81 × 51, 80 pairs a row). Every tenth grid row is
    ///    clipped at 250 and counts for nothing: n = 45 · 80 = 3 600. Every eighth column moves
    ///    by two: 10 + 10 pairs a row, moved = 900, f = 0.25, −log2(0.75) = 0.41504,
    ///    3 600 · 0.41504 / 32 = 46.7: 46 bits.
    func testTheCreditOfThreeFramesWorkedOutAgain() {
        var dice = Dice(s: 0x5EED)
        let wall = Picture(width: 640, height: 480, dice: &dice) { _, _ in 100 }
        let fourth = Picture(width: 640, height: 480, dice: &dice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        let fortieth = Picture(width: 640, height: 480, dice: &dice) { gx, _ in gx % 40 == 0 ? 101 : 100 }
        let small = Picture(width: 322, height: 203, bytesPerRow: 336, dice: &dice) { _, gy in gy % 10 == 0 ? 250 : 100 }
        let smallMoved = Picture(width: 322, height: 203, bytesPerRow: 336, dice: &dice) { gx, gy in
            gy % 10 == 0 ? 250 : gx % 8 == 0 ? 102 : 100
        }
        let cases: [(String, Picture, Picture, Int, Int, Int)] = [
            ("every fourth column", wall, fourth, 19_080, 9_480, 64),
            ("every fortieth column", wall, fortieth, 19_080, 840, 38),
            ("small, padded rows, clipped rows", small, smallMoved, 3_600, 900, 46),
        ]
        for (name, before, after, n, moved, credit) in cases {
            let expected = Self.reference(after, previous: before)
            XCTAssertEqual(expected.pairs, n, name)
            XCTAssertEqual(expected.moved, moved, name)
            XCTAssertEqual(expected.credit, credit, name)

            var pool = fresh()
            XCTAssertEqual(Self.feed(&pool, before), 0, "the first frame has nothing to be compared with")
            XCTAssertEqual(pool.stats.lastUnhealthy, .noPrevious)
            XCTAssertEqual(Self.feed(&pool, after), credit, name)
            XCTAssertEqual(pool.stats.lastPairs, n, name)
            XCTAssertEqual(pool.stats.lastFraction, Double(moved) / Double(n), name)
            XCTAssertEqual(pool.stats.credit, credit, name)
            XCTAssertEqual(pool.stats.cameraBits, credit, name)
            XCTAssertEqual(pool.stats.framesHealthy, 1, name)
            // And back again: the statistic is the same in both directions.
            XCTAssertEqual(Self.feed(&pool, before), credit, name)
        }
    }

    /// Random pictures with every way a pair can fail to be eligible, against the reference.
    func testCreditAgreesWithTheSpecificationOnRandomPictures() {
        var dice = Dice(s: 77)
        var credited = 0, unhealthy = 0
        for round in 0 ..< 40 {
            let width = 200 + Int(dice.next() % 500), height = 120 + Int(dice.next() % 400)
            let bytesPerRow = width + Int(dice.next() % 3) * 16
            let base = 20 + Int(dice.next() % 215), spread = [0, 1, 2, 5, 9][round % 5], noise = [1, 2, 3, 6][round % 4]
            var pictureDice = Dice(s: dice.next() | 1)
            let texture = (0 ..< 4096).map { _ in Int(pictureDice.next() % UInt64(spread + 1)) }
            let first = Picture(width: width, height: height, bytesPerRow: bytesPerRow, dice: &dice) { gx, gy in
                max(0, min(255, base + texture[(gx * 31 + gy * 17) % 4096]))
            }
            var noiseDice = Dice(s: dice.next() | 1)
            let second = Picture(width: width, height: height, bytesPerRow: bytesPerRow, dice: &dice) { gx, gy in
                let wobble = Int(noiseDice.next() % UInt64(noise)) - noise / 2
                return max(0, min(255, base + texture[(gx * 31 + gy * 17) % 4096] + wobble))
            }
            // Skip the rare picture whose credit sits on a rounding edge of the reference.
            let n = Self.statisticOnly(second, previous: first)
            if n.onEdge { continue }
            let expected = Self.reference(second, previous: first)
            var pool = fresh()
            Self.feed(&pool, first)
            XCTAssertEqual(Self.feed(&pool, second), expected.credit, "picture \(round)")
            XCTAssertEqual(pool.stats.lastPairs, expected.pairs, "picture \(round)")
            if expected.credit > 0 { credited += 1 } else { unhealthy += 1 }
        }
        XCTAssertGreaterThan(credited, 6)
        XCTAssertGreaterThan(unhealthy, 6)
    }

    /// Whether the reference's credit for this pair of frames lies within rounding of a whole number.
    static func statisticOnly(_ now: Picture, previous: Picture) -> (onEdge: Bool, Int) {
        var n = 0, moved = 0
        for y in stride(from: 0, to: now.height, by: 4) {
            for x in stride(from: 0, to: now.width - 4, by: 4) {
                let a = Int(now.luma[y * now.bytesPerRow + x]), a0 = Int(previous.luma[y * previous.bytesPerRow + x])
                let b = Int(now.luma[y * now.bytesPerRow + x + 4]), b0 = Int(previous.luma[y * previous.bytesPerRow + x + 4])
                guard min(a, b, a0, b0) >= 24, max(a, b, a0, b0) <= 232,
                      abs(a - b) <= 4, abs(a0 - b0) <= 4, abs(a0 - a) <= 4, abs(b0 - b) <= 4 else { continue }
                n += 1
                if (a0 - a) != (b0 - b) { moved += 1 }
            }
        }
        guard n > 0, moved > 0, moved < n else { return (false, n) }
        let f = Double(moved) / Double(n)
        let bits = Double(n) * (-log(max(f, 1 - f)) / log(2.0)) / 32
        return (abs(bits - bits.rounded()) <= 1e-6, n)
    }

    // MARK: - Release: only at 512, 32 bytes for every 512 newly credited bits

    /// The pool against a model that only counts: credit saturates at 512, one output of 32
    /// bytes is taken exactly when credit is 512 and the buffer has room, and takes it to 0.
    func testReleaseFollowsTheCountingModelThroughRandomCreditAndTakes() {
        var dice = Dice(s: 4242)
        var pictureDice = Dice(s: 9)
        let wall = Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 100 }
        let fourth = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        let fortieth = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 40 == 0 ? 101 : 100 }
        // 4 740 pairs. Every fourth column: 2 340 move, far over the cap. Every fortieth: 180
        // move, f = 0.038, 4 740 · 0.0559 / 32 = 8.3: 8 bits.
        let steps: [(Picture, Int)] = [(fourth, 64), (fortieth, 8)]
        XCTAssertEqual(Self.reference(fourth, previous: wall).credit, 64)
        XCTAssertEqual(Self.reference(fortieth, previous: wall).credit, 8)
        var pool = fresh()
        Self.feed(&pool, wall)
        var credit = 0, buffered = 0, released = 0, cameraBits = 0, lastWasWall = true
        var seen = Set<Data>()
        var motion = 0.0
        for step in 0 ..< 2500 {
            switch dice.next() % 10 {
            case 0 ..< 4:
                // A credited camera frame: the wall and a moved picture, turn about.
                let choice = steps[Int(dice.next() % 3) / 2]
                let bits = Self.feed(&pool, lastWasWall ? choice.0 : wall)
                if lastWasWall {
                    XCTAssertEqual(bits, choice.1)
                    lastWasWall = false
                } else {
                    XCTAssertTrue(bits == 64 || bits == 8)      // back to the wall: the same credit as going there
                    lastWasWall = true
                }
                cameraBits += bits
                credit = min(512, credit + bits)
            case 4 ..< 8:
                // Lively motion: 3 bits, once every axis has shown eight values.
                for _ in 0 ..< 1 + Int(dice.next() % 40) {
                    motion += 1
                    let before = pool.stats.motionHealthy
                    pool.mixMotion(accelerometer: (motion, motion * 2, motion * 3), gyroscope: (motion * 5, motion * 7, motion * 11),
                                   timestamp: motion / 100)
                    if pool.stats.motionHealthy > before { credit = min(512, credit + 3) }
                    if credit == 512, buffered + 32 <= 768 {
                        credit = 0
                        buffered += 32
                        released += 1
                    }
                }
            default:
                let want = [32, 1, 384, 31, 768, 100][Int(dice.next() % 6)]
                let got = pool.take(want)
                if want <= buffered {
                    XCTAssertEqual(got?.count, want, "step \(step)")
                    buffered -= want
                    if let got, want >= 16 { XCTAssertTrue(seen.insert(got).inserted, "the same bytes handed out twice") }
                } else {
                    XCTAssertNil(got, "step \(step)")
                }
            }
            if credit == 512, buffered + 32 <= 768 {
                credit = 0
                buffered += 32
                released += 1
            }
            XCTAssertEqual(pool.stats.credit, credit, "step \(step)")
            XCTAssertEqual(pool.stats.buffered, buffered, "step \(step)")
            XCTAssertEqual(pool.stats.outputsReleased, released, "step \(step)")
            XCTAssertEqual(pool.stats.cameraBits, cameraBits, "step \(step)")
            XCTAssertLessThanOrEqual(pool.stats.credit, 512)
            XCTAssertLessThanOrEqual(pool.stats.buffered, 768)
        }
        XCTAssertGreaterThan(released, 100)
    }

    /// Eight frames of 64 bits make one output, at the eighth and not before; 170 motion samples
    /// (510 bits) make none, the 171st does, and the bit over is dropped, not carried.
    func testAnOutputAtExactly512AndNothingCarriedOver() {
        var pictureDice = Dice(s: 3)
        let wall = Picture(width: 640, height: 480, dice: &pictureDice) { _, _ in 100 }
        let moved = Picture(width: 640, height: 480, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        var pool = fresh()
        Self.feed(&pool, wall)
        for output in 1 ... 3 {
            for frame in 1 ... 8 {
                XCTAssertEqual(pool.stats.outputsReleased, output - 1)
                XCTAssertEqual(pool.stats.credit, (frame - 1) * 64)
                XCTAssertNil(pool.take(32 * output), "nothing more before the eighth frame")
                XCTAssertEqual(Self.feed(&pool, frame % 2 == 1 ? moved : wall), 64)
            }
            XCTAssertEqual(pool.stats.outputsReleased, output)
            XCTAssertEqual(pool.stats.credit, 0)
            XCTAssertEqual(pool.stats.buffered, 32 * output)
        }

        var still = fresh()
        var t = 0.0
        func sample(_ pool: inout PadEntropyPool) {
            t += 1
            pool.mixMotion(accelerometer: (t, -t, t * 3), gyroscope: (t / 7, t * t, 1 / t), timestamp: t / 100)
        }
        for _ in 0 ..< 7 { sample(&still) }
        XCTAssertEqual(still.stats.motionHealthy, 0, "seven samples cannot show eight values")
        for n in 1 ... 170 {
            sample(&still)
            XCTAssertEqual(still.stats.credit, 3 * n)
        }
        XCTAssertEqual(still.stats.outputsReleased, 0)
        sample(&still)
        XCTAssertEqual(still.stats.outputsReleased, 1, "513 offered: 512 taken")
        XCTAssertEqual(still.stats.credit, 0, "the bit over is dropped")
        for _ in 1 ... 170 { sample(&still) }
        XCTAssertEqual(still.stats.outputsReleased, 1, "the next output needs 512 again, not 511")
        sample(&still)
        XCTAssertEqual(still.stats.outputsReleased, 2)
    }

    /// Each output depends on everything mixed before it, credited or not, and on nothing mixed
    /// after it: one changed byte in the padding of one frame changes that output and every later one.
    func testEveryOutputFollowsWhatWasMixedSinceTheOneBefore() {
        var pictureDice = Dice(s: 5)
        let wall = Picture(width: 320, height: 240, bytesPerRow: 336, dice: &pictureDice) { _, _ in 100 }
        let moved = Picture(width: 320, height: 240, bytesPerRow: 336, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        func outputs(changing changed: Int?) -> [Data] {
            var pool = fresh()
            Self.feed(&pool, wall)
            for frame in 0 ..< 32 {
                var picture = frame % 2 == 0 ? moved : wall
                // The last byte of the buffer: padding after the last row, never a pixel.
                if frame == changed { picture.luma[picture.luma.count - 1] ^= 1 }
                XCTAssertEqual(Self.feed(&pool, picture), 64)
            }
            XCTAssertEqual(pool.stats.outputsReleased, 4)
            return (0 ..< 4).map { _ in pool.take(32)! }
        }
        let plain = outputs(changing: nil)
        XCTAssertEqual(Set(plain).count, 4)
        XCTAssertEqual(plain, outputs(changing: nil), "the pool has no randomness of its own")
        for changed in [0, 7, 8, 15, 16, 20, 31] {
            let other = outputs(changing: changed)
            for k in 0 ..< 4 {
                if k < changed / 8 {
                    XCTAssertEqual(other[k], plain[k], "frame \(changed) cannot reach back to output \(k)")
                } else {
                    XCTAssertNotEqual(other[k], plain[k], "output \(k) must depend on frame \(changed)")
                }
            }
        }
    }

    func testAFullBufferHoldsCreditAt512AndGivesOneOutputWhenRoomIsMade() {
        var pictureDice = Dice(s: 6)
        let wall = Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 100 }
        let moved = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        var pool = fresh()
        Self.feed(&pool, wall)
        for frame in 0 ..< 24 * 8 { Self.feed(&pool, frame % 2 == 0 ? moved : wall) }
        XCTAssertEqual(pool.stats.outputsReleased, 24)
        XCTAssertEqual(pool.stats.buffered, 768)
        XCTAssertEqual(pool.stats.credit, 0)
        for frame in 0 ..< 40 { Self.feed(&pool, frame % 2 == 0 ? moved : wall) }
        XCTAssertEqual(pool.stats.outputsReleased, 24, "full: nothing is released")
        XCTAssertEqual(pool.stats.credit, 512, "and credit waits at 512, however much more is offered")
        XCTAssertEqual(pool.stats.cameraBits, (24 * 8 + 40) * 64)
        XCTAssertEqual(pool.take(1)?.count, 1)
        XCTAssertEqual(pool.stats.outputsReleased, 24, "one byte of room is not room for an output")
        XCTAssertEqual(pool.take(31)?.count, 31)
        XCTAssertEqual(pool.stats.outputsReleased, 25, "room for one: the waiting 512 become one output")
        XCTAssertEqual(pool.stats.credit, 0)
        XCTAssertEqual(pool.take(384)?.count, 384)
        XCTAssertEqual(pool.stats.outputsReleased, 25, "one, not as many as there is room for")
        XCTAssertEqual(pool.stats.buffered, 384)
    }

    // MARK: - The grid: rows of bytesPerRow, and never a byte outside the buffer

    /// Every small size, with rows longer than the picture, in a buffer that ends with the last
    /// pixel: one byte read past it would be outside the allocation.
    func testTheGridOnOddAndTinyPicturesInBuffersWithNoByteToSpare() {
        for width in 1 ... 13 {
            for height in 1 ... 13 {
                for extra in [0, 1, 3, 16] {
                    let bytesPerRow = width + extra, count = (height - 1) * bytesPerRow + width
                    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
                    defer { buffer.deallocate() }
                    for i in 0 ..< count {
                        let x = i % bytesPerRow, y = i / bytesPerRow
                        buffer[i] = x < width ? UInt8(1 + (x * 7 + y * 13) % 250) : 0xFF        // padding is 0xFF
                    }
                    let raw = UnsafeRawBufferPointer(buffer)
                    guard let grid = PadEntropyPool.subsample(raw, width: width, height: height, bytesPerRow: bytesPerRow) else {
                        XCTFail("\(width) × \(height), rows of \(bytesPerRow)")
                        continue
                    }
                    XCTAssertEqual(grid.width, (width + 3) / 4)
                    XCTAssertEqual(grid.height, (height + 3) / 4)
                    XCTAssertEqual(grid.samples.count, grid.width * grid.height)
                    for gy in 0 ..< grid.height {
                        for gx in 0 ..< grid.width {
                            XCTAssertEqual(grid.samples[gy * grid.width + gx], UInt8(1 + (gx * 4 * 7 + gy * 4 * 13) % 250),
                                           "\(width) × \(height), rows of \(bytesPerRow): sample (\(gx), \(gy))")
                        }
                    }
                    // One byte short, and the same numbers describe more than there is.
                    if count > 1 {
                        let short = UnsafeRawBufferPointer(rebasing: raw[0 ..< count - 1])
                        XCTAssertNil(PadEntropyPool.subsample(short, width: width, height: height, bytesPerRow: bytesPerRow))
                    }
                    // Through the pool: mixed, no credit, nothing read outside.
                    var pool = fresh()
                    XCTAssertEqual(pool.mixCamera(luma: raw, width: width, height: height, bytesPerRow: bytesPerRow, chroma: nil,
                                                  timestamps: (0, 0)), 0)
                    XCTAssertEqual(pool.mixCamera(luma: raw, width: width, height: height, bytesPerRow: bytesPerRow, chroma: nil,
                                                  timestamps: (1, 1)), 0)
                    XCTAssertEqual(pool.stats.framesSeen, 2)
                    XCTAssertEqual(pool.stats.lastUnhealthy, .identical)
                }
            }
        }
    }

    func testNumbersThatDoNotDescribeTheBufferAreRefusedWithoutOverflow() {
        let bytes = [UInt8](repeating: 90, count: 4096)
        bytes.withUnsafeBytes { raw in
            let huge = Int.max, wrong: [(Int, Int, Int)] = [
                (0, 1, 1), (1, 0, 1), (-1, 4, 4), (4, -1, 4), (64, 64, 63), (64, 65, 64), (65, 64, 64),
                (huge, 1, huge), (1, huge, 1), (1, huge, huge), (huge, huge, huge), (2, huge / 2 + 2, 2),
                (1, 2, huge), (4, 3, huge / 2 + 1), (Int.min, 1, 1), (1, Int.min, 1), (1, 1, Int.min), (64, 64, -64),
                (4097, 1, 4097), (1, 4097, 1),
            ]
            for (width, height, bytesPerRow) in wrong {
                XCTAssertNil(PadEntropyPool.subsample(raw, width: width, height: height, bytesPerRow: bytesPerRow),
                             "\(width) × \(height), rows of \(bytesPerRow)")
                var pool = fresh()
                XCTAssertEqual(pool.mixCamera(luma: raw, width: width, height: height, bytesPerRow: bytesPerRow, chroma: nil,
                                              timestamps: (0, 0)), 0)
                XCTAssertEqual(pool.stats.lastUnhealthy, .geometry)
                XCTAssertEqual(pool.stats.framesSeen, 1, "still mixed")
            }
            // The edges that do fit.
            XCTAssertNotNil(PadEntropyPool.subsample(raw, width: 64, height: 64, bytesPerRow: 64))
            XCTAssertNotNil(PadEntropyPool.subsample(raw, width: 4096, height: 1, bytesPerRow: huge))
            XCTAssertNotNil(PadEntropyPool.subsample(raw, width: 1, height: 4096, bytesPerRow: 1))
            XCTAssertNotNil(PadEntropyPool.subsample(raw, width: 1, height: 2, bytesPerRow: 4095))
            XCTAssertNil(PadEntropyPool.subsample(raw, width: 2, height: 2, bytesPerRow: 4095))
        }
        let empty = UnsafeRawBufferPointer(start: nil, count: 0)
        XCTAssertNil(PadEntropyPool.subsample(empty, width: 1, height: 1, bytesPerRow: 1))
        var pool = fresh()
        XCTAssertEqual(pool.mixCamera(luma: empty, width: 0, height: 0, bytesPerRow: 0, chroma: empty, timestamps: (.nan, 0)), 0)
    }

    // MARK: - What the numbers shown to the user depend on

    /// `stats`, the description and the mirror are functions of what the sensors delivered and
    /// of how many bytes were taken. They do not depend on the seed, so not on the state, and
    /// not on the bytes off the grid that only the state has seen: nothing of an output can be
    /// worked out from them.
    func testStatsDependOnTheInputsOnTheGridAndNeverOnTheStateOrTheOutputs() {
        func run(seed: Data, offGrid: UInt64) -> (stats: [PadEntropyPool.Stats], text: [String], out: Data) {
            var pictureDice = Dice(s: 11), noise = Dice(s: offGrid)
            var pool = PadEntropyPool(seed: seed)!
            var stats: [PadEntropyPool.Stats] = [], text: [String] = []
            var out = Data()
            for frame in 0 ..< 40 {
                // A wall; every fourth column a step brighter; every fortieth; every pair moving.
                var picture = Picture(width: 320, height: 240, bytesPerRow: 336, dice: &pictureDice) { gx, _ in
                    [100, gx % 4 == 0 ? 101 : 100, gx % 40 == 0 ? 101 : 100, gx % 2 == 0 ? 101 : 100, 100][frame % 5]
                }
                // Other bytes off the grid, the same grid.
                for i in picture.luma.indices where (i % 336) % 4 != 0 { picture.luma[i] = UInt8(truncatingIfNeeded: noise.next() >> 16) }
                Self.feed(&pool, picture, time: Double(frame))
                let t = Double(frame)
                pool.mixMotion(accelerometer: (t, t * 2, t * 3), gyroscope: (t * 4, t * 5, t * 6), timestamp: t)
                if frame % 9 == 8, let taken = pool.take(32) { out += taken }
                stats.append(pool.stats)
                text.append("\(pool) \(String(reflecting: pool))")
                var dumped = ""
                dump(pool, to: &dumped)
                text.append(dumped)
            }
            return (stats, text, out)
        }
        let a = run(seed: Self.seed, offGrid: 1)
        let b = run(seed: Data(repeating: 0xA5, count: 64), offGrid: 1)
        let c = run(seed: Self.seed, offGrid: 2)
        XCTAssertGreaterThanOrEqual(a.stats.last?.outputsReleased ?? 0, 2)
        XCTAssertGreaterThan(Set(a.stats.map(\.lastFraction)).count, 3, "the numbers must have something to say")
        XCTAssertFalse(a.out.isEmpty)
        XCTAssertEqual(a.stats, b.stats, "another seed: the same numbers")
        XCTAssertEqual(a.text, b.text)
        XCTAssertNotEqual(a.out, b.out, "and other bytes")
        XCTAssertEqual(a.stats, c.stats, "other bytes off the grid: the same numbers")
        XCTAssertEqual(a.text, c.text)
        XCTAssertNotEqual(a.out, c.out, "and other bytes")
        // Nothing but counts in what is printed: no byte array, no hex of a state.
        for line in a.text {
            XCTAssertFalse(line.contains("0x"), line)
            XCTAssertLessThan(line.count, 900, "a dump of the pool is its stats, not its arrays")
        }
        let labels = Mirror(reflecting: fresh()).children.map(\.label)
        XCTAssertEqual(labels, ["stats"])
        for child in Mirror(reflecting: PadEntropyPool.Stats()).children {
            XCTAssertTrue(child.value is Int || child.value is Double || child.value is PadEntropyPool.Unhealthy?,
                          "\(child.label ?? "?") is not a count")
        }
    }

    // MARK: - Motion: all six axes, with numbers

    func testMotionNeedsEightDistinctNumbersOnEveryOneOfTheSixAxes() {
        func run(_ axis: Int, values: (Int) -> Double, samples: Int = 300) -> PadEntropyPool.Stats {
            var pool = fresh()
            for n in 0 ..< samples {
                var v = (0 ..< 6).map { Double(n * ($0 + 2)) + 0.5 }
                v[axis] = values(n)
                pool.mixMotion(accelerometer: (v[0], v[1], v[2]), gyroscope: (v[3], v[4], v[5]), timestamp: Double(n) / 100)
            }
            return pool.stats
        }
        for axis in 0 ..< 6 {
            XCTAssertEqual(run(axis) { _ in 9.81 }.motionHealthy, 0, "axis \(axis) constant")
            XCTAssertEqual(run(axis) { Double($0 % 7) }.motionHealthy, 0, "axis \(axis) shows seven values")
            XCTAssertEqual(run(axis) { Double($0 % 8) }.motionHealthy, 293, "axis \(axis) shows eight: credited from the eighth sample")
            // Samples 7 … 99 are credited (93). From sample 100 the axis repeats one number: the
            // window of 50 still holds eight numbers up to sample 142 (43 more), then no longer.
            XCTAssertEqual(run(axis) { $0 < 100 ? Double($0) : 5 }.motionHealthy, 93 + 43,
                           "axis \(axis) stops moving: credit ends when the window holds fewer than eight values")
            // Zero and minus zero are one value.
            XCTAssertEqual(run(axis) { [0.0, -0.0, 1, 2, 3, 4, 5, 6][$0 % 8] }.motionHealthy, 0, "axis \(axis): 0 and −0 are one number")
            // What is not a number is not a value: seven numbers and a NaN, an infinity or NaNs
            // with different payloads do not make eight.
            XCTAssertEqual(run(axis) { $0 % 8 == 7 ? .nan : Double($0 % 8) }.motionHealthy, 0, "axis \(axis): seven numbers and NaN")
            XCTAssertEqual(run(axis) { $0 % 8 == 7 ? .infinity : Double($0 % 8) }.motionHealthy, 0, "axis \(axis): seven numbers and ∞")
            XCTAssertEqual(run(axis) { $0 % 2 == 0 ? 1.0 : Double(nan: UInt64($0), signaling: false) }.motionHealthy, 0,
                           "axis \(axis): one number and many NaNs")
            XCTAssertEqual(run(axis) { _ in .nan }.credit, 0)
        }
        XCTAssertEqual(run(0) { Double($0) }.motionHealthy, 293)
        XCTAssertEqual(run(0) { Double($0) }.outputsReleased, 293 / 171, "171 samples of 3 bits for 512")
        XCTAssertEqual(PadEntropyPool.distinctNumbers([]), 0)
        XCTAssertEqual(PadEntropyPool.distinctNumbers([1.5, 1.5, -1.5, 0.0, -0.0, .nan, .infinity, -.infinity, .leastNonzeroMagnitude,
                                                       Double(nan: 7, signaling: true)].map(\.bitPattern)), 4)
    }

    // MARK: - Inputs with no randomness in them

    /// What must yield nothing however long it lasts.
    func testInputsWithNothingInThemYieldNoOutput() {
        // 320 × 240: a grid of 80 × 60, 4 740 pairs.
        var pictureDice = Dice(s: 21)
        let wall = Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 100 }
        let brighter = Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 101 }
        let gradient = Picture(width: 320, height: 240, dice: &pictureDice) { gx, gy in 60 + gx + gy / 3 }
        let gradientUp = Picture(width: 320, height: 240, dice: &pictureDice) { gx, gy in 62 + gx + gy / 3 }
        // 60 pairs of 4 740 move: 1.3 %, under the 2 % a noisy sensor must show.
        let sparse = Picture(width: 320, height: 240, dice: &pictureDice) { gx, gy in gx == 40 && gy % 2 == 0 ? 101 : 100 }
        let half = Picture(width: 160, height: 120, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        // 160 × 96: 39 · 24 = 936 pairs, under 2 000.
        let tiny = Picture(width: 160, height: 96, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        let tinyWall = Picture(width: 160, height: 96, dice: &pictureDice) { _, _ in 100 }
        let dark = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 21 : 20 }
        let darkWall = Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 20 }
        let bright = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 236 : 235 }
        let brightWall = Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 235 }
        let checker = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 2 == 0 ? 101 : 100 }
        let edges = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 2 == 0 ? 60 : 180 }
        let edgesMoved = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 2 == 0 ? 61 : 180 }
        let jumps = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 105 : 100 }

        let cases: [(String, [Picture], PadEntropyPool.Unhealthy)] = [
            ("the same frame for ever", [wall], .identical),
            ("the same grid, other bytes off it", [wall, Picture(width: 320, height: 240, dice: &pictureDice) { _, _ in 100 }], .identical),
            ("the whole picture one step brighter and back", [wall, brighter], .still),
            ("a gradient two steps brighter and back", [gradient, gradientUp], .still),
            ("one pair in a hundred moving", [wall, sparse], .still),
            ("every pair moving", [wall, checker], .busy),
            ("a picture of edges", [edges, edgesMoved], .fewPairs),
            ("too dark", [darkWall, dark], .fewPairs),
            ("too bright", [brightWall, bright], .fewPairs),
            ("every sample that changes jumps by five", [wall, jumps], .still),
            ("too small", [tinyWall, tiny], .fewPairs),
            ("two sizes in turn", [wall, half], .noPrevious),
        ]
        for (name, pictures, reason) in cases {
            var pool = fresh()
            for frame in 0 ..< 120 {
                XCTAssertEqual(Self.feed(&pool, pictures[frame % pictures.count], time: Double(frame) / 30), 0, name)
            }
            XCTAssertEqual(pool.stats.framesSeen, 120, name)
            XCTAssertEqual(pool.stats.framesHealthy, 0, name)
            XCTAssertEqual(pool.stats.lastUnhealthy, reason, name)
            XCTAssertEqual(pool.stats.credit, 0, name)
            XCTAssertNil(pool.take(1), name)
            XCTAssertNil(pool.contribution(system: Data(repeating: 1, count: 384)), "\(name): never the system's bytes alone")
        }

        // Motion: a phone that reports the same six numbers, with timestamps that move.
        var pool = fresh()
        for n in 0 ..< 5000 {
            pool.mixMotion(accelerometer: (0.01, -0.02, -0.98), gyroscope: (0, 0, 0), timestamp: Double(n) / 100,
                           gyroscopeTimestamp: Double(n) / 100 + 0.003)
        }
        XCTAssertEqual(pool.stats.motionSamples, 5000)
        XCTAssertEqual(pool.stats.motionHealthy, 0)
        XCTAssertNil(pool.take(1))
        // Nothing at all, and a pool that was wiped.
        var untouched = fresh()
        XCTAssertNil(untouched.take(1))
        XCTAssertNil(untouched.take(0))
        XCTAssertNil(untouched.take(-1))
        XCTAssertNil(untouched.take(Int.max))
        var wiped = fresh()
        for frame in 0 ..< 16 { Self.feed(&wiped, frame % 2 == 0 ? wall : half) }
        wiped.wipe()
        let moved = Picture(width: 320, height: 240, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        var alive = fresh()
        Self.feed(&alive, wall)
        XCTAssertEqual(Self.feed(&alive, moved), 64, "the picture a living pool credits in full")
        for frame in 0 ..< 64 { XCTAssertEqual(Self.feed(&wiped, frame % 2 == 0 ? wall : moved), 0) }
        XCTAssertNil(wiped.take(1))
        XCTAssertEqual(wiped.stats.credit, 0)
    }

    /// The limit §4 states ("it cannot tell noise from a moving picture"), pinned so that nobody
    /// reads the health check as a measurement: two fixed pictures shown in turn, and six
    /// counters in place of the motion sensors, hold no randomness and are credited in full.
    /// What comes out is then only as unpredictable as the seed and `S`, the system generator.
    /// If the check is ever made to catch these, change this test with it.
    func testKnownLimitAPictureLoopAndCountingSensorsAreCreditedLikeNoise() {
        var pictureDice = Dice(s: 31)
        let one = Picture(width: 640, height: 480, dice: &pictureDice) { _, _ in 100 }
        let two = Picture(width: 640, height: 480, dice: &pictureDice) { gx, _ in gx % 4 == 0 ? 101 : 100 }
        var camera = fresh()
        for frame in 0 ..< 97 { Self.feed(&camera, frame % 2 == 0 ? one : two, time: Double(frame) / 30) }
        XCTAssertEqual(camera.stats.framesHealthy, 96)
        XCTAssertEqual(camera.stats.outputsReleased, 12)
        XCTAssertNotNil(camera.contribution(system: Data(repeating: 0, count: 384)), "a whole contribution from two still pictures")

        var motion = fresh()
        for n in 0 ..< 7 + 171 * 12 {
            let t = Double(n)
            motion.mixMotion(accelerometer: (t, t, t), gyroscope: (t, t, t), timestamp: t / 100)
        }
        XCTAssertEqual(motion.stats.outputsReleased, 12)
        XCTAssertNotNil(motion.contribution(system: Data(repeating: 0, count: 384)), "and one from six counters")
    }
}

/// Review of the pad frames on the optical channel (PADLINK.md §5.1): what parses, for every
/// `(kind, index, total)` there is, what a build without Padlink makes of it, and what the
/// exchange and the handshake do with frames nobody following the specification would show.
final class PadFrameReviewTests: XCTestCase {
    typealias Exchange = OrbitPadExchange

    static func raw(kind: UInt8, index: Int, total: Int, session: UInt8, payload: [UInt8]) -> [UInt8] {
        var b: [UInt8] = [kind << 7 | UInt8(index), UInt8(total), session] + payload
        let crc = OrbitCode.crc16(b[...])
        b += [UInt8(crc >> 8), UInt8(crc & 0xFF)]
        return b
    }

    /// All 2 · 128 · 256 headers. A frame parses if and only if it is one a build without
    /// Padlink parses (`0 < total ≤ 127`, `index < total`) or one of the 17 pad shapes
    /// (`kind 0`, `total 200`, `index ≤ 16`); every pad shape is refused by the old rule.
    func testFrameParsingOverEveryKindIndexAndTotal() {
        var padShapes = 0, oldShapes = 0
        var payload = [UInt8](repeating: 0, count: 26)
        for kind in UInt8(0) ... 1 {
            for index in 0 ..< 128 {
                for total in 0 ..< 256 {
                    for i in payload.indices { payload[i] = UInt8(truncatingIfNeeded: index &* 31 &+ total &* 7 &+ i &* 3 &+ Int(kind)) }
                    let session = UInt8(truncatingIfNeeded: index ^ total)
                    let bytes = Self.raw(kind: kind, index: index, total: total, session: session, payload: payload)
                    let old = total > 0 && total <= 127 && index < total
                    let pad = kind == 0 && total == 200 && index <= 16
                    XCTAssertFalse(old && pad)
                    let frame = OrbitCode.Frame(bytes: bytes)
                    XCTAssertEqual(frame != nil, old || pad, "kind \(kind), index \(index), total \(total)")
                    guard let frame else { continue }
                    if pad { padShapes += 1 } else { oldShapes += 1 }
                    XCTAssertEqual(frame.isPad, pad)
                    XCTAssertEqual(frame.kind, kind)
                    XCTAssertEqual(frame.index, index)
                    XCTAssertEqual(frame.total, total)
                    XCTAssertEqual(frame.session, session)
                    XCTAssertEqual(frame.payload, payload)
                    XCTAssertEqual(frame.bytes, bytes)
                    XCTAssertEqual(Exchange.parse(frame) != nil, pad && (index < 16 || Self.wellFormedStatus(payload)))
                }
            }
        }
        XCTAssertEqual(padShapes, 17)
        XCTAssertEqual(oldShapes, 2 * (1 ... 127).reduce(0, +))
    }

    static func wellFormedStatus(_ p: [UInt8]) -> Bool {
        let round = Int(p[0]) << 8 | Int(p[1]), floor = Int(p[20]) << 8 | Int(p[21])
        return p[22] == 1 && p[23] == 0 && p[24] == 0 && p[25] == 0 && floor <= round
    }

    /// Any one or two wrong bits in the 31 bytes of a pad frame, and any other length: nothing.
    func testADamagedPadFrameDoesNotParse() {
        let status = Exchange.frame(.status(.init(round: 7, have: 0x8421, floor: 2)), session: OrbitCode.padSessionLow)
        let data = Exchange.frame(.data(round: 0xFFFE, index: 15, chunk: (0 ..< 24).map { UInt8($0 * 9) }), session: OrbitCode.padSessionHigh)
        for frame in [status, data] {
            let good = frame.bytes
            XCTAssertEqual(OrbitCode.Frame(bytes: good), frame)
            for i in 0 ..< good.count * 8 {
                var one = good
                one[i / 8] ^= 1 << UInt8(i % 8)
                XCTAssertNil(OrbitCode.Frame(bytes: one), "bit \(i)")
                for j in stride(from: i + 1, to: good.count * 8, by: 1) {
                    var two = one
                    two[j / 8] ^= 1 << UInt8(j % 8)
                    if OrbitCode.Frame(bytes: two) != nil { XCTFail("bits \(i) and \(j)") }
                }
            }
            for length in 0 ... 64 where length != good.count {
                XCTAssertNil(OrbitCode.Frame(bytes: Array((good + good + good).prefix(length))))
            }
        }
    }

    /// `parse` over frames built in memory, where nothing has checked the header: every kind,
    /// every index a frame can carry, every total, payloads of every length.
    func testTheExchangeReadsOnlyThe17PadShapesHoweverTheFrameWasMade() {
        var dice = PadPoolReviewTests.Dice(s: 99)
        var read = 0
        for kind in UInt8(0) ... 1 {
            for index in 0 ..< 127 {
                for total in [0, 1, 16, 17, 18, 127, 128, 199, 200, 201, 255] {
                    var payload = (0 ..< 26).map { _ in UInt8(truncatingIfNeeded: dice.next() >> 8) }
                    if index % 2 == 0 {                      // a well-formed STATUS body
                        payload[20] = 0
                        payload[21] = 0
                        payload[22] = 1
                        payload[23] = 0
                        payload[24] = 0
                        payload[25] = 0
                    }
                    var frame = OrbitCode.Frame(kind: kind, index: index, total: total, session: OrbitCode.padSessionHigh, payload: payload)
                    let shape = kind == 0 && total == 200 && index <= 16
                    let expected = shape && (index < 16 || Self.wellFormedStatus(payload))
                    XCTAssertEqual(Exchange.parse(frame) != nil, expected, "kind \(kind), index \(index), total \(total)")
                    if expected { read += 1 }
                    switch Exchange.parse(frame) {
                    case .data(let round, let i, let chunk)?:
                        XCTAssertEqual(round, UInt16(payload[0]) << 8 | UInt16(payload[1]))
                        XCTAssertEqual(i, index)
                        XCTAssertEqual(chunk, Array(payload[2...]))
                    case .status(let s)?:
                        XCTAssertEqual(s.round, UInt16(payload[0]) << 8 | UInt16(payload[1]))
                        XCTAssertEqual(s.have, UInt16(payload[2]) << 8 | UInt16(payload[3]))
                        XCTAssertEqual(s.digest, Array(payload[4 ..< 12]))
                        XCTAssertEqual(s.previousDigest, Array(payload[12 ..< 20]))
                        XCTAssertEqual(s.floor, 0)
                    case nil:
                        break
                    }
                    // A payload that is not 26 bytes is read by nothing.
                    for length in [0, 1, 2, 22, 23, 25, 27, 64] {
                        frame.payload = Array((payload + payload + payload).prefix(length))
                        XCTAssertNil(Exchange.parse(frame))
                    }
                }
            }
        }
        XCTAssertGreaterThan(read, 16)
    }

    /// An exchange fed anything at all, at any time, in any state: it never traps, its round
    /// never goes backward, it hands out an index once, and what it shows is always a pad frame
    /// of its own that names its round, a zero STATUS whenever it has read nothing for a second.
    func testTheExchangeSurvivesArbitraryFramesClocksAndCallbacks() {
        var dice = PadPoolReviewTests.Dice(s: 0xF00D)
        func random(_ n: UInt64) -> Int { Int(dice.next() % n) }
        let rounds: [UInt16] = [0, 1, 2, 3, 254, 255, 256, 0x7FFF, 0x8000, 0xFFFC, 0xFFFD, 0xFFFE, 0xFFFF]
        for trial in 0 ..< 300 {
            let start = rounds[random(UInt64(rounds.count))], floor = rounds[random(UInt64(rounds.count))]
            let low = trial % 2 == 0
            var x = Exchange(localIsLow: low, cardLow: Data([1]), cardHigh: Data(), startRound: start, floor: floor)
            XCTAssertEqual(x.round % 2 == 0 || x.round == 0xFFFF, true, "start \(start)")
            XCTAssertGreaterThanOrEqual(x.round, start)
            var now = 100.0, lastRead: Double?
            var handed = Set<UInt16>(), waiting: [UInt16] = []
            for _ in 0 ..< 400 {
                let before = x.round
                switch random(10) {
                case 0 ..< 5:
                    var payload = (0 ..< 26).map { _ in UInt8(truncatingIfNeeded: dice.next() >> 8) }
                    let near = UInt16(truncatingIfNeeded: Int(x.round) + random(3) - (random(4) == 0 ? 1 : 0))
                    let round = random(8) == 0 ? rounds[random(UInt64(rounds.count))] : near
                    payload[0] = UInt8(round >> 8)
                    payload[1] = UInt8(round & 0xFF)
                    let index = random(6) == 0 ? random(127) : random(17)
                    if index == 16, random(4) > 0 {
                        let f = random(3) == 0 ? round : UInt16(random(UInt64(round) + 1))
                        payload[20] = UInt8(f >> 8)
                        payload[21] = UInt8(f & 0xFF)
                        payload[22] = 1
                        payload[23] = 0
                        payload[24] = 0
                        payload[25] = 0
                        if random(3) == 0 { for i in 4 ..< 20 { payload[i] = 0 } }
                    }
                    let session = random(5) == 0 ? x.session : x.peerSession
                    let frame = OrbitCode.Frame(kind: random(12) == 0 ? 1 : 0, index: index, total: random(12) == 0 ? 17 : 200,
                                                session: session, payload: payload)
                    let good = session == x.peerSession && Exchange.parse(frame) != nil
                    let live = lastRead.map { now >= $0 && now - $0 <= 1.0 } ?? false
                    if !live { lastRead = nil }
                    let events = x.receive(frame, now: now)
                    if good { lastRead = now } else { XCTAssertTrue(events.isEmpty) }
                    for event in events {
                        if case .store(let index, let block) = event {
                            XCTAssertTrue(handed.insert(index).inserted, "index \(index) handed over twice")
                            XCTAssertEqual(index, x.round)
                            XCTAssertEqual(block.count, 384)
                            XCTAssertLessThan(index, 0xFFFF)
                            waiting.append(index)
                        }
                    }
                case 5 ..< 8:
                    let live = lastRead.map { now >= $0 && now - $0 <= 1.0 } ?? false
                    if !live { lastRead = nil }
                    var asked = false
                    let frame = x.nextFrame(now: now) {
                        asked = true
                        switch random(5) {
                        case 0: return nil
                        case 1: return Data(repeating: 3, count: 383)
                        default: return Data((0 ..< 384).map { _ in UInt8(truncatingIfNeeded: dice.next() >> 8) })
                        }
                    }
                    XCTAssertFalse(asked && !live)
                    XCTAssertEqual(frame.session, x.session)
                    switch Exchange.parse(frame) {
                    case .data(let round, _, _)?:
                        XCTAssertTrue(live)
                        XCTAssertEqual(round, x.round)
                        XCTAssertNotEqual(round, 0xFFFF, "no block has the last index")
                    case .status(let s)?:
                        XCTAssertEqual(s.round, x.round)
                        XCTAssertLessThanOrEqual(s.floor, s.round)
                        if !live { XCTAssertTrue(OrbitPadExchangeTests.isZeroStatus(frame)) }
                    case nil:
                        XCTFail("it showed a frame it would not read itself")
                    }
                case 8:
                    if random(3) == 0 {
                        x.taint(now: now)
                        lastRead = nil
                    } else if random(2) == 0, !waiting.isEmpty {
                        x.stored(index: waiting.remove(at: random(UInt64(waiting.count))), ok: random(3) > 0)
                    } else {
                        x.stored(index: rounds[random(UInt64(rounds.count))], ok: random(2) == 0)
                    }
                default:
                    now += [0, 0.01, 0.25, 0.25, 0.25, 0.99, 1.0, 1.01, 30, -0.5, -50][random(11)]
                }
                XCTAssertGreaterThanOrEqual(x.round, before)
                if before == 0xFFFF { XCTAssertTrue(x.isEnded) }
                XCTAssertEqual(x.progress.round, x.round)
            }
        }
    }

    // MARK: - A card frame in the pad phase (§5.2 rule 8)

    /// The peer starts its handshake over while we are in the pad phase. Its card frames change
    /// nothing in the exchange, do not keep it live, and are told apart from everything else by
    /// the handshake, whatever session byte the peer's new handshake picked: ours, or one of
    /// the two pad bytes.
    func testACardFrameInThePadPhaseIsSeenAsOneAndChangesNothing() throws {
        func card(_ name: String) throws -> ContactCard {
            try ContactCard(signing: LocalIdentity.generate(), name: name, timestamp: 1_900_000_000,
                            reachability: Reachability(apnsTopic: "app.nxtptt.NXTPTT", relayMailbox: .random(count: 16)))
        }
        let alice = try card("Alice"), bob = try card("Bob")
        for ours in [UInt8(7), OrbitCode.padSessionLow, OrbitCode.padSessionHigh] {
            var a = OrbitHandshake(card: alice, session: ours), b = OrbitHandshake(card: bob, session: 9)
            // Before anything else: all 17 pad shapes, under every session byte that matters,
            // are nothing to a handshake that has read no card yet. They start no collection.
            for session in [UInt8(9), ours, OrbitCode.padSessionLow, OrbitCode.padSessionHigh] {
                for index in 0 ... 16 {
                    let frame = OrbitCode.Frame(kind: 0, index: index, total: OrbitCode.padTotal, session: session,
                                                payload: [0, 0, 0, 0] + [UInt8](repeating: 0, count: 18) + [1])
                    XCTAssertNil(a.receive(frame))
                    XCTAssertEqual(a.collected.have, 0)
                    XCTAssertEqual(a.collected.of, 0)
                }
            }
            for _ in 0 ..< 3 where !(a.isComplete && b.isComplete) {
                for f in b.frames { _ = a.receive(f) }
                for f in a.frames { _ = b.receive(f) }
            }
            let low = try XCTUnwrap(a.localIsLow)
            var x = Exchange(localIsLow: low, cardLow: try XCTUnwrap(a.cardLow), cardHigh: try XCTUnwrap(a.cardHigh), startRound: 0, floor: 0)
            let hello = Exchange.frame(.status(.init(round: 0, have: 0, floor: 0)), session: x.peerSession)
            XCTAssertFalse(a.isCardFrame(hello))
            XCTAssertTrue(x.receive(hello, now: 0).isEmpty)
            XCTAssertTrue(x.peerSeen)
            let shown = x.nextFrame(now: 0.25) { Data(repeating: 0x5A, count: 384) }
            XCTAssertLessThan(shown.index, 16, "live: its own DATA")
            XCTAssertFalse(a.isCardFrame(shown), "our own pad frame in the peer's glass")
            for f in OrbitHandshake.split(kind: 0, session: ours, message: alice.encoded) {
                XCTAssertFalse(a.isCardFrame(f), "our own card in the peer's glass")
            }

            for theirs in [UInt8(9), 200, ours, x.peerSession, x.session] {
                let again = OrbitHandshake(card: bob, session: theirs)
                for frame in again.frames {
                    XCTAssertTrue(a.isCardFrame(frame), "session \(theirs): the peer started over")
                    XCTAssertNil(a.receive(frame), "a completed handshake takes nothing")
                    var copy = x
                    XCTAssertTrue(copy.receive(frame, now: 0.5).isEmpty)
                    XCTAssertEqual(copy.progress, x.progress)
                    XCTAssertEqual(copy.nextFrame(now: 0.5) { nil }, { var y = x; return y.nextFrame(now: 0.5) { nil } }())
                    // It is not a pad frame: read at 1.2 s, it does not keep a phone live that
                    // last read one at 0 s.
                    var late = x
                    XCTAssertTrue(late.receive(frame, now: 1.2).isEmpty)
                    XCTAssertFalse(late.isLive(at: 1.2))
                    XCTAssertTrue(OrbitPadExchangeTests.isZeroStatus(late.nextFrame(now: 1.2) { Data(repeating: 1, count: 384) }))
                    XCTAssertEqual(late.round, 1, "and the round it had begun is over")
                }
                // The ACK of a handshake is not a card frame.
                var theirsDone = OrbitHandshake(card: bob, session: theirs)
                for f in OrbitHandshake.split(kind: 0, session: ours, message: alice.encoded) { _ = theirsDone.receive(f) }
                for frame in theirsDone.frames where frame.kind == 1 { XCTAssertFalse(a.isCardFrame(frame)) }
            }
        }
    }
}
