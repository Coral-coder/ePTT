import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The entropy pool behind a phone's contributions to a one-time pad (PADLINK.md §4).
///
/// A contribution is `S XOR E`: `S` from the system generator, `E` from this pool. The pool
/// exists so that the pad does not rest on the system generator alone: it mixes what the front
/// camera and the motion sensors deliver while the pairing screen is open, and releases 32 bytes
/// for every 512 bits it has *credited* to them.
///
/// Everything is mixed; little is credited. The credit is a deliberately small, capped estimate
/// and the check that goes with it only shows that a sensor is live and noisy. It cannot tell
/// noise from a moving picture, and it has not been measured on phones (§4, "Status of A1").
///
/// The pool has no clock, no randomness and no storage of its own: the caller seeds it (the app
/// with system random bytes, tests with fixed ones) and feeds it. Its state, its buffered outputs
/// and the camera grid it keeps are secret. They live only here, are never encoded, printed or
/// reflected, and are zeroed by `wipe()` when the pairing screen closes.
public struct PadEntropyPool: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let stateLength = 64
    /// One release: the first 32 bytes of a SHA-512.
    public static let outputLength = 32
    /// Credit saturates here, and an output is taken only at exactly this much.
    public static let creditPerOutput = 512
    /// Outputs wait in a buffer of at most this many bytes (two contributions).
    public static let bufferLimit = 768
    /// One phone's contribution to a pad block.
    public static let contributionLength = 384
    /// The most one camera frame is credited, whatever its statistic says.
    public static let cameraCreditLimit = 64
    /// Credit for one accelerometer-plus-gyroscope sample pair while all six axes are lively.
    public static let motionCredit = 3
    /// An axis is lively while its last `motionWindow` samples show `motionDistinct` different
    /// numbers.
    public static let motionWindow = 50, motionDistinct = 8

    /// Why a camera frame earned no credit.
    public enum Unhealthy: Equatable, Sendable {
        /// Nothing to compare it with: the first frame, or the first of a new size.
        case noPrevious
        /// Width, height and row length do not fit the bytes given.
        case geometry
        /// Its grid is the previous frame's: a frozen or repeated picture.
        case identical
        /// Fewer than 2000 eligible pairs: too dark, too bright, too busy or too small.
        case fewPairs
        /// Under 2 % of the pairs moved against each other: no visible noise.
        case still
        /// Over 90 % did: the whole picture is changing.
        case busy
    }

    /// Numbers for the diagnostics line of the pairing result panel. None of them is, or depends
    /// on, the pool's state or anything it released: they are counts of what the sensors
    /// delivered and of what was taken. `lastPairs` and `lastFraction` are a statistic of one
    /// frame's grid (together they give the number of its pairs that moved), so they do say
    /// something about that frame: they are for the panel, not for a log kept frame by frame.
    public struct Stats: Equatable, Sendable {
        /// Camera frames mixed.
        public var framesSeen = 0
        /// Camera frames that were credited.
        public var framesHealthy = 0
        /// `n` of the last frame that had a previous one: eligible pairs.
        public var lastPairs = 0
        /// `f` of that frame: the fraction of eligible pairs with `e ≠ 0`.
        public var lastFraction = 0.0
        /// Why the last unhealthy frame earned nothing; nil if there has been none.
        public var lastUnhealthy: Unhealthy?
        /// Bits credited to camera frames so far, before saturation (for "credit per second").
        public var cameraBits = 0
        /// Motion sample pairs mixed, and how many of them were credited.
        public var motionSamples = 0, motionHealthy = 0
        /// Credit now, 0…512.
        public var credit = 0
        /// Outputs released so far (32 bytes each).
        public var outputsReleased = 0
        /// Bytes waiting for `take`.
        public var buffered = 0
    }

    public private(set) var stats = Stats()

    private var state: [UInt8]
    private var mixCounter: UInt64 = 0
    private var outputCounter: UInt64 = 0
    private var credit = 0
    private var buffer: [UInt8] = []
    /// The previous frame's luma on a grid of every 4th pixel of every 4th row. Only this is
    /// kept, never a frame.
    private var grid: [UInt8] = []
    private var gridWidth = 0, gridHeight = 0
    /// The last `motionWindow` bit patterns of each of the six axes.
    private var axes = [[UInt64]](repeating: [], count: 6)
    private var wiped = false

    private static let mixLabel = Data("NXTPTT pad mix".utf8)
    private static let outLabel = Data("NXTPTT pad out".utf8)

    /// A pool whose 64-byte state is `seed`: system random bytes in the app, so that the state is
    /// never a known constant. Nil unless the seed is exactly 64 bytes. The seed earns no credit.
    public init?(seed: Data) {
        guard seed.count == Self.stateLength else { return nil }
        state = [UInt8](seed)
    }

    // MARK: - Sources

    /// Mixes one camera frame, all of it, and credits it by the statistic of §4.
    ///
    /// Call it for every frame the front camera delivers, before any frame is dropped as busy.
    /// `luma` is the luma plane, `height` rows of `bytesPerRow` bytes of which the first `width`
    /// are pixels; `chroma` the CbCr plane if there is one; `timestamps` the frame's own
    /// presentation time in seconds and the time of the callback in any monotonic tick count.
    ///
    /// Returns the bits credited to this frame (0…64): a number, not a secret.
    @discardableResult
    public mutating func mixCamera(luma: UnsafeRawBufferPointer, width: Int, height: Int, bytesPerRow: Int,
                                   chroma: UnsafeRawBufferPointer?,
                                   timestamps: (frame: Double, callback: UInt64)) -> Int {
        guard !wiped else { return 0 }
        mix(source: 1) { hasher in
            var header = Data()
            header.appendBE(timestamps.frame.bitPattern)
            header.appendBE(timestamps.callback)
            for value in [width, height, bytesPerRow, luma.count, chroma?.count ?? 0] {
                header.appendBE(UInt64(truncatingIfNeeded: value))
            }
            hasher.update(data: header)
            hasher.update(bufferPointer: luma)
            if let chroma { hasher.update(bufferPointer: chroma) }
        }
        stats.framesSeen += 1

        guard let current = Self.subsample(luma, width: width, height: height, bytesPerRow: bytesPerRow) else {
            // A frame we cannot lay out is still mixed, but it is no reference for the next one.
            Self.wipe(&grid)
            grid = []
            gridWidth = 0
            gridHeight = 0
            return unhealthy(.geometry)
        }
        var previous = grid
        let comparable = current.width == gridWidth && current.height == gridHeight && !previous.isEmpty
        grid = current.samples
        gridWidth = current.width
        gridHeight = current.height
        defer { Self.wipe(&previous) }
        guard comparable else { return unhealthy(.noPrevious) }

        let (pairs, moved) = Self.statistic(current: current.samples, previous: previous,
                                            width: current.width, height: current.height)
        stats.lastPairs = pairs
        stats.lastFraction = pairs > 0 ? Double(moved) / Double(pairs) : 0
        guard current.samples != previous else { return unhealthy(.identical) }
        guard pairs >= 2000 else { return unhealthy(.fewPairs) }
        // 0.02 ≤ f ≤ 0.90 in whole numbers, so the two ends do not depend on rounding.
        guard moved * 50 >= pairs else { return unhealthy(.still) }
        guard moved * 10 <= pairs * 9 else { return unhealthy(.busy) }

        let f = Double(moved) / Double(pairs)
        let estimate = (Double(pairs) * -log2(max(f, 1 - f)) / 32).rounded(.down)
        let bits = estimate.isFinite ? Int(min(Double(Self.cameraCreditLimit), max(0, estimate))) : 0
        stats.framesHealthy += 1
        stats.cameraBits += bits
        add(credit: bits)
        return bits
    }

    /// Mixes one accelerometer-plus-gyroscope sample pair (raw, 100 Hz, while the screen is up)
    /// and credits it 3 bits, but only while every one of the six axes shows at least 8 distinct
    /// values among its last 50 samples: a phone lying on a table, or a sensor that repeats
    /// itself, earns nothing. A value is a finite number: NaN and the infinities count for
    /// nothing whatever their bit patterns, and −0 is 0.
    ///
    /// `timestamp` is the accelerometer sample's own; pass the gyroscope sample's too where the
    /// two sensors stamp their samples separately, so that each is mixed with its timestamp.
    public mutating func mixMotion(accelerometer: (x: Double, y: Double, z: Double),
                                   gyroscope: (x: Double, y: Double, z: Double), timestamp: TimeInterval,
                                   gyroscopeTimestamp: TimeInterval? = nil) {
        guard !wiped else { return }
        let values = [accelerometer.x, accelerometer.y, accelerometer.z, gyroscope.x, gyroscope.y, gyroscope.z]
        mix(source: 2) { hasher in
            var bytes = Data()
            for value in values { bytes.appendBE(value.bitPattern) }
            bytes.appendBE(timestamp.bitPattern)
            if let gyroscopeTimestamp { bytes.appendBE(gyroscopeTimestamp.bitPattern) }
            hasher.update(data: bytes)
        }
        stats.motionSamples += 1

        var lively = true
        for (i, value) in values.enumerated() {
            axes[i].append(value.bitPattern)
            if axes[i].count > Self.motionWindow { axes[i].removeFirst(axes[i].count - Self.motionWindow) }
            // A value that is not a number is a broken sensor: the sample earns nothing, and in
            // the window it does not count towards the eight.
            if !value.isFinite || Self.distinctNumbers(axes[i]) < Self.motionDistinct { lively = false }
        }
        guard lively else { return }
        stats.motionHealthy += 1
        add(credit: Self.motionCredit)
    }

    // MARK: - Release

    /// Takes `count` bytes of released output, oldest first. Nil, taking nothing, unless that
    /// many are waiting: with no credit there is no contribution and the exchange waits. Bytes
    /// handed out are gone from the pool; no byte is ever returned twice.
    public mutating func take(_ count: Int) -> Data? {
        guard count > 0, count <= buffer.count else { return nil }
        let out = Data(buffer[0 ..< count])
        let rest = Array(buffer[count...])
        Self.wipe(&buffer)
        buffer = rest
        stats.buffered = buffer.count
        // Room again: credit that was waiting at 512 may now become an output.
        release()
        return out
    }

    /// One contribution to a pad block (§4): `S XOR E`. `S` is `system`, 384 bytes the caller
    /// has just drawn from the system generator; `E` is the next 384 bytes released by this
    /// pool. So a contribution is never worse than the system generator, and is more than it
    /// exactly as far as the credit above is right.
    ///
    /// Nil, taking nothing, unless `system` is 384 bytes and the pool has 384 waiting: with no
    /// credit there is no contribution, never one made of `S` alone.
    public mutating func contribution(system: Data) -> Data? {
        guard system.count == Self.contributionLength, let pool = take(Self.contributionLength) else { return nil }
        return Data(zip(system, pool).map { $0 ^ $1 })
    }

    /// Zeroes the state, the buffered outputs and everything kept from the sensors. The pool is
    /// finished afterwards: it mixes nothing and releases nothing. For when the pairing screen
    /// closes.
    public mutating func wipe() {
        Self.wipe(&state)
        Self.wipe(&buffer)
        buffer = []
        Self.wipe(&grid)
        grid = []
        gridWidth = 0
        gridHeight = 0
        axes = [[UInt64]](repeating: [], count: 6)
        credit = 0
        stats.credit = 0
        stats.buffered = 0
        wiped = true
    }

    // MARK: - Inside

    /// `state = SHA-512("NXTPTT pad mix" ‖ state ‖ source (u8) ‖ counter (u64) ‖ bytes)`. The
    /// counter runs over every mix of the pool, whatever its source, so no two mixes hash the
    /// same prefix.
    private mutating func mix(source: UInt8, _ bytes: (inout SHA512) -> Void) {
        var hasher = SHA512()
        hasher.update(data: Self.mixLabel)
        state.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        var head = Data([source])
        head.appendBE(mixCounter)
        hasher.update(data: head)
        bytes(&hasher)
        let digest = hasher.finalize()
        state.withUnsafeMutableBytes { target in digest.withUnsafeBytes { target.copyMemory(from: $0) } }
        mixCounter &+= 1
    }

    /// Credit saturates at 512: what is offered beyond that is dropped, because a 64-byte state
    /// cannot hold more than it.
    private mutating func add(credit bits: Int) {
        credit = min(Self.creditPerOutput, credit + max(0, bits))
        release()
    }

    /// An output is taken only when credit is 512, and sets it to 0. So every 32 output bytes
    /// follow 512 newly credited bits mixed since the previous output, and no two outputs come
    /// from one state. While the buffer is full the pool keeps mixing and releases nothing.
    private mutating func release() {
        if credit == Self.creditPerOutput, buffer.count + Self.outputLength <= Self.bufferLimit {
            var hasher = SHA512()
            hasher.update(data: Self.outLabel)
            state.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data.be(outputCounter))
            let digest = hasher.finalize()
            digest.withUnsafeBytes { buffer.append(contentsOf: $0.prefix(Self.outputLength)) }
            outputCounter &+= 1
            credit = 0
            stats.outputsReleased += 1
        }
        stats.credit = credit
        stats.buffered = buffer.count
    }

    private mutating func unhealthy(_ reason: Unhealthy) -> Int {
        stats.lastUnhealthy = reason
        return 0
    }

    /// Luma on a grid of every 4th pixel of every 4th row, or nil if the numbers do not describe
    /// the buffer. Nothing here trusts them: a wrong size must not read outside `luma`.
    static func subsample(_ luma: UnsafeRawBufferPointer, width: Int, height: Int,
                          bytesPerRow: Int) -> (samples: [UInt8], width: Int, height: Int)? {
        guard width > 0, height > 0, bytesPerRow >= width else { return nil }
        let (lastRow, overflow) = (height - 1).multipliedReportingOverflow(by: bytesPerRow)
        let (needed, overflow2) = lastRow.addingReportingOverflow(width)
        guard !overflow, !overflow2, needed <= luma.count else { return nil }
        let w = (width + 3) / 4, h = (height + 3) / 4
        var samples = [UInt8](repeating: 0, count: w * h)
        for gy in 0 ..< h {
            let row = gy * 4 * bytesPerRow
            for gx in 0 ..< w { samples[gy * w + gx] = luma[row + gx * 4] }
        }
        return (samples, w, h)
    }

    /// The pair statistic of §4. For horizontally adjacent grid samples `(a, b)` and the same
    /// pair `(a′, b′)` in the previous frame, the pair is eligible if all four values are within
    /// 24…232, `|a−b| ≤ 4`, `|a′−b′| ≤ 4`, `|a′−a| ≤ 4` and `|b′−b| ≤ 4`: a flat, quiet patch that
    /// is neither clipped nor an edge. `e = (a′−a) − (b′−b)` takes out what moved both samples
    /// together. Returns `n`, the eligible pairs, and how many of them have `e ≠ 0`.
    static func statistic(current: [UInt8], previous: [UInt8], width: Int, height: Int) -> (pairs: Int, moved: Int) {
        guard width > 1, height > 0, current.count == width * height, previous.count == current.count else { return (0, 0) }
        var pairs = 0, moved = 0
        for gy in 0 ..< height {
            let row = gy * width
            for gx in 0 ..< (width - 1) {
                let a = Int(current[row + gx]), b = Int(current[row + gx + 1])
                let a0 = Int(previous[row + gx]), b0 = Int(previous[row + gx + 1])
                guard min(a, b, a0, b0) >= 24, max(a, b, a0, b0) <= 232,
                      abs(a - b) <= 4, abs(a0 - b0) <= 4, abs(a0 - a) <= 4, abs(b0 - b) <= 4 else { continue }
                pairs += 1
                if (a0 - a) - (b0 - b) != 0 { moved += 1 }
            }
        }
        return (pairs, moved)
    }

    /// How many different finite numbers these bit patterns hold. Counting the patterns
    /// themselves would take a NaN, an infinity or −0 beside 0 for one more value, and NaNs
    /// with different payloads for as many values as there are payloads.
    static func distinctNumbers(_ patterns: [UInt64]) -> Int {
        var seen = Set<UInt64>()
        for pattern in patterns {
            let value = Double(bitPattern: pattern)
            if value.isFinite { seen.insert(value == 0 ? 0 : pattern) }
        }
        return seen.count
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
    }

    // MARK: - Nothing secret is printed

    public var description: String {
        "PadEntropyPool(credit: \(stats.credit), buffered: \(stats.buffered), released: \(stats.outputsReleased))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["stats": stats], displayStyle: .struct) }
}
