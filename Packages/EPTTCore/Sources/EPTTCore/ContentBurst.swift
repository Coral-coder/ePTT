import Foundation

/// Text and picture messages, carried exactly like voice (PROTOCOL.md §7.1): a signed
/// BURST_START whose codec says what the item is, the item cut into chunks sent as the frames
/// of VOICE packets (one chunk per packet), and a BURST_END whose frame count is the number of
/// chunks. Same burst key, same envelopes, same relay.
public enum ContentBurst {
    /// Bytes per chunk: the same size the rekey messages are cut to, so every packet stays in
    /// the 1 120-byte shield bucket even with a group signature.
    public static let chunkBytes = 880
    public static let maxTextBytes = 4_096
    /// Pictures are recompressed to fit this before sending (about 460 packets).
    public static let maxImageBytes = 400_000
    /// A command is one byte; a little room for later ones.
    public static let maxControlBytes = 64

    public static func maxBytes(for codec: VoiceCodecID) -> Int {
        switch codec {
        case .text: return maxTextBytes
        case .jpeg: return maxImageBytes
        case .control: return maxControlBytes
        case .opus, .pcm16: return 0
        }
    }

    public static func maxChunks(for codec: VoiceCodecID) -> UInt32 {
        UInt32((maxBytes(for: codec) + chunkBytes - 1) / chunkBytes)
    }

    /// The item cut into chunks. Nil if it is empty, too big for its kind, or not a content codec.
    public static func chunks(_ data: Data, codec: VoiceCodecID) -> [Data]? {
        guard codec.isContent, !data.isEmpty, data.count <= maxBytes(for: codec) else { return nil }
        if codec == .text, String(data: data, encoding: .utf8) == nil { return nil }
        var out: [Data] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: chunkBytes, limitedBy: data.endIndex) ?? data.endIndex
            out.append(Data(data[offset..<end]))
            offset = end
        }
        return out
    }
}

/// Collects one content burst's chunks as they arrive, in any order and with duplicates.
public struct ContentAssembly {
    public let codec: VoiceCodecID
    public private(set) var parts: [UInt32: Data] = [:]
    /// From BURST_END: how many chunks the item has.
    public private(set) var total: UInt32?
    public private(set) var bytes = 0
    /// Something arrived that no honest sender makes (too many chunks, an oversized chunk, too
    /// many bytes): the burst is dropped.
    public private(set) var isBroken = false

    public init(codec: VoiceCodecID) {
        self.codec = codec
        isBroken = !codec.isContent
    }

    /// A VOICE packet's frames, the first at `index`.
    public mutating func add(index: UInt32, frames: [Data]) {
        guard !isBroken else { return }
        let limit = ContentBurst.maxChunks(for: codec)
        for (offset, frame) in frames.enumerated() {
            let i = index &+ UInt32(offset)
            guard i < limit, i >= index, frame.count <= ContentBurst.chunkBytes, !frame.isEmpty else {
                isBroken = true
                return
            }
            if let total, i >= total {
                isBroken = true
                return
            }
            guard parts[i] == nil else { continue }   // a copy
            parts[i] = frame
            bytes += frame.count
            if bytes > ContentBurst.maxBytes(for: codec) {
                isBroken = true
                return
            }
        }
    }

    /// The BURST_END's frame count.
    public mutating func end(frameCount: UInt32) {
        guard !isBroken else { return }
        if let total, total != frameCount {
            isBroken = true
            return
        }
        guard frameCount >= 1, frameCount <= ContentBurst.maxChunks(for: codec),
              parts.keys.allSatisfy({ $0 < frameCount }) else {
            isBroken = true
            return
        }
        total = frameCount
    }

    public var isComplete: Bool {
        guard !isBroken, let total else { return false }
        return parts.count == Int(total)
    }

    /// The whole item, once complete (text must be valid UTF-8).
    public func assembled() -> Data? {
        guard isComplete, let total else { return nil }
        var out = Data(capacity: bytes)
        for i in 0..<total {
            guard let part = parts[i] else { return nil }
            out.append(part)
        }
        if codec == .text, String(data: out, encoding: .utf8) == nil { return nil }
        return out
    }
}
