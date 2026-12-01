import Foundation
import EPTTCore

/// User preferences.
struct Settings: Codable, Equatable {
    var displayName: String = ""
    /// Whether the user chose `displayName` (onboarding or Settings). Until then onboarding shows.
    var nameConfirmed = false
    var stunEnabled = true
    /// Extra candidates to advertise, e.g. an overlay-VPN host name ("me.tailnet.ts.net:47474").
    var staticCandidates: [String] = []
    /// Forward received audio to the watch app (when it is open). On by default; stored under a new
    /// key, so the old default-off setting ("forwardAudioToWatch") no longer applies.
    var playOnWatch = true
    /// Leave messages in the iCloud relay for people who couldn't be reached directly.
    var relayEnabled = true
    /// Give the paired Apple Watch this identity so it can talk without the iPhone nearby.
    var standaloneWatch = true
    /// Use the 911 Hz chirp instead of the classic 1800 Hz one.
    var deepChirp = false
    /// The talk screen's little wave follows the real audio (sent or heard). Off: the animation.
    var liveWaveform = false
    /// Beep when the other side releases. Nextel didn't, so it's off by default.
    var rogerBeep = false
    /// Mark what we send as replayable: recipients may play it again for an hour.
    var allowReplay = false
    /// Do Not Disturb until this moment (`distantFuture`: until turned off); nil when off.
    /// Messages are held on the phone instead of played, except from priority contacts.
    var quietUntil: Date?
    /// Contacts whose messages and call alerts break through Do Not Disturb.
    var priorityContacts: [IdentityID] = []
    var selectedChannel: ChannelID?
    /// How the Talk screen is laid out (Settings › Talk screen).
    var talkLayout: TalkLayout = .classic
    /// Up to three channels kept at the top of the Pinned layout.
    var pinnedChannels: [ChannelID] = []

    var parsedStaticCandidates: [Candidate] {
        staticCandidates.compactMap(Settings.parseCandidate)
    }

    /// Parses "host:port", "1.2.3.4:port" or "[v6]:port".
    static func parseCandidate(_ text: String) -> Candidate? {
        let s = text.trimmingCharacters(in: .whitespaces)
        var host: Substring, portText: Substring
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            host = s[s.index(after: s.startIndex)..<close]
            portText = s[s.index(after: close)...].drop { $0 == ":" }
        } else if let colon = s.lastIndex(of: ":") {
            host = s[..<colon]
            portText = s[s.index(after: colon)...]
        } else {
            return nil
        }
        guard let port = UInt16(portText), port != 0, !host.isEmpty else { return nil }
        return Candidate(address: String(host), port: port) ?? .host(String(host), port: port)
    }
}

/// How a transmission reached (or failed to reach) someone.
enum Route: String, Codable {
    case nearby          // peer-to-peer Wi-Fi (AWDL) or Bluetooth
    case localNetwork    // same Wi-Fi / LAN
    case overlay         // an overlay VPN address (Tailscale and similar)
    case internet        // direct over the public internet
    case relay           // iCloud store-and-forward
    case failed

    var label: String {
        switch self {
        case .nearby: return "Nearby (peer-to-peer)"
        case .localNetwork: return "Local network"
        case .overlay: return "Overlay VPN"
        case .internet: return "Internet (direct)"
        case .relay: return "iCloud relay"
        case .failed: return "Not delivered"
        }
    }

    /// Short form for status lines: "WI-FI", "BLUETOOTH / PEER-TO-PEER", …
    var shortLabel: String {
        switch self {
        case .nearby: return "Nearby"
        case .localNetwork: return "Wi-Fi"
        case .overlay: return "VPN"
        case .internet: return "Internet"
        case .relay: return "iCloud relay"
        case .failed: return "Failed"
        }
    }

    var symbol: String {
        switch self {
        case .nearby: return "antenna.radiowaves.left.and.right"
        case .localNetwork: return "wifi"
        case .overlay: return "network.badge.shield.half.filled"
        case .internet: return "globe"
        case .relay: return "icloud"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

/// One entry of the "Recent transfers" list.
struct TransferRecord: Codable, Identifiable {
    struct Leg: Codable, Hashable {
        var peer: String
        var route: Route
        /// Why a failed leg failed, in plain words.
        var reason: String? = nil
    }

    var id = UUID()
    var date: Date
    var outgoing: Bool
    var channel: String
    var seconds: Double
    var legs: [Leg]
    /// Which channel it was on (records before this was added have none; match by name).
    var channelID: ChannelID? = nil
}

/// Everything the app persists besides private keys, as one JSON file in Application Support.
struct PersistedState: Codable {
    var settings = Settings()
    var contacts: [Contact] = []
    var channels: [Channel] = []
    /// Push tokens, kept so reachability is known on a cold launch before iOS re-delivers them.
    var pttToken: Data?
    var deviceToken: Data?
    /// Secret relay mailbox shared with contacts (PROTOCOL.md §11).
    var relayMailbox: Data?
    /// Relay records we uploaded, with their expiry, so we can delete them.
    var relayUploads: [String: Date] = [:]
    /// Newest first, capped.
    var transfers: [TransferRecord] = []
    /// Talk-group QR codes we handed out (encoded `GroupJoinCode`s), until they expire.
    var joinCodes: [Data] = []
    /// Talk-group codes we scanned (encoded `GroupJoinCode`s) whose group key hasn't arrived yet.
    var pendingJoins: [Data] = []
    /// Join requests we turned down (group ID + identity ID), so retries don't ask again.
    var deniedJoins: [Data] = []
    /// Contacts who told us (HELLO) they're on Do Not Disturb, and whether we break through.
    var peerQuiet: [PeerQuiet] = []
    /// The paired Apple Watch app's push token, shared with contacts (PROTOCOL.md §11).
    var watchToken: Data?
    /// The watch took over (its app was opened): this phone stays quiet until its app is opened.
    var watchPrimary = false
    /// When this phone last took over; a watch claim older than this is stale.
    var lastPhoneClaim: Date?
    /// Talk groups we left. An invite for one of these is refused (and answered with another
    /// GROUP_LEAVE) until we scan the group's code again: otherwise a member who missed the
    /// leave, or an old invite in the relay, would quietly put us back.
    var leftGroups: [ChannelID] = []
    /// People we blocked: nothing from them is accepted on any path, they're out of the groups
    /// we share, and they can't be added back (by link or by someone's invite) until unblocked.
    var blocked: [BlockedPerson] = []
    /// Contacts who reset our secure link from their side: how often, and when last. Shown on
    /// their page, and the last date limits how soon another reset of theirs is accepted.
    var linkResets: [LinkResets] = []
    /// Contacts with a one-time pad (docs/PADLINK.md): what may be known about it outside the
    /// pad file. Flags, dates and counts only; never a pad byte.
    var pads: [PadRecord] = []
}

/// What this phone remembers about a contact's one-time pad outside the pad file
/// (docs/PADLINK.md §6.1, §7.3). Nothing here is secret: the pad's bytes, cells and keys live
/// in the pad file alone, which is in no backup and is not shared with the Apple Watch or the
/// notification extension. This record is what still says "this link is held to the pad" when
/// that file is gone.
struct PadRecord: Codable, Equatable {
    var id: IdentityID
    /// A first block was stored for this contact. Cleared only by removing the pad or the
    /// contact: set with no readable pad file, the pad was lost (reinstall, restore).
    var hasPad = false
    /// §7.3: from now on this link starts and restarts only through the pad, and carries
    /// nothing until the pad is mixed into its keys. Stays set when the pad file is lost.
    var established = false
    /// Restarts without the pad that this contact's phone asked for and this phone refused
    /// (often the only sign that their phone lost its pad), and when the last one came.
    var refusedRestarts = 0
    var refusedAt: Date?
    /// We hold no pad, but their phone sent pad fields: it still has one for this link.
    var peerHoldsPad = false
    /// When the first block was stored.
    var made: Date?
    /// §7.2, the phone whose identity sorts higher: it starts the first mix itself only if
    /// the link is still not pad-seeded at this time (60 seconds after it could have started).
    var firstMixAfter: Date?
    /// §7.2: a pad offer from an epoch past 0 was made. It is not made again by itself; the
    /// next pairing, a valid pad tag from them, or a reset by hand lets it be tried again.
    var mixTried = false
    /// §7.3 rule 5: when this phone last restarted the link by itself.
    var lastAutoRestart: Date?
    /// The offer the session had last answered when this pad's first block was stored. If
    /// that answer named a link cell, it was a cell of an earlier pad (since removed or lost),
    /// and block indexes start again with a new pad: the tidy-up of §6.3 must not spend the
    /// new pad's cell of the same name for it. An ID, never a pad byte.
    var answeredBefore: MessageID?

    init(id: IdentityID) { self.id = id }
}

extension PadRecord {
    /// Only the contact has to be readable. A flag that does not decode keeps its default,
    /// and a record is never dropped whole for one bad field: losing `established` would
    /// quietly take the link off the pad.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(IdentityID.self, forKey: .id)
        hasPad = (try? c.decodeIfPresent(Bool.self, forKey: .hasPad)) ?? false
        established = (try? c.decodeIfPresent(Bool.self, forKey: .established)) ?? false
        refusedRestarts = (try? c.decodeIfPresent(Int.self, forKey: .refusedRestarts)) ?? 0
        refusedAt = try? c.decodeIfPresent(Date.self, forKey: .refusedAt)
        peerHoldsPad = (try? c.decodeIfPresent(Bool.self, forKey: .peerHoldsPad)) ?? false
        made = try? c.decodeIfPresent(Date.self, forKey: .made)
        firstMixAfter = try? c.decodeIfPresent(Date.self, forKey: .firstMixAfter)
        mixTried = (try? c.decodeIfPresent(Bool.self, forKey: .mixTried)) ?? false
        lastAutoRestart = try? c.decodeIfPresent(Date.self, forKey: .lastAutoRestart)
        answeredBefore = try? c.decodeIfPresent(MessageID.self, forKey: .answeredBefore)
    }
}

struct PeerQuiet: Codable, Equatable {
    var id: IdentityID
    var breaksThrough: Bool
}

/// A contact started our session over from their side (they lost their state, or tapped Reset
/// secure link). A reset somebody didn't expect is worth noticing: it is also what a thief of
/// their identity keys would have to do.
struct LinkResets: Codable, Equatable {
    var id: IdentityID
    var count: Int
    var last: Date
}

/// Someone blocked (Settings › Blocked people). The name is what they called themselves when
/// they were blocked; they're no longer a contact.
struct BlockedPerson: Codable, Equatable, Identifiable {
    var id: IdentityID
    var name: String
    var date: Date
}

enum Store {
    private static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("eptt-state.json")
    }

    /// The state file exists but couldn't be read (the phone hasn't been unlocked since it
    /// started, so file protection still applies): never write over it with an empty state.
    private(set) static var readFailed = false

    static func load() -> PersistedState {
        let data: Data
        do {
            data = try Data(contentsOf: url)
            readFailed = false
        } catch {
            readFailed = FileManager.default.fileExists(atPath: url.path)
            return PersistedState()
        }
        do {
            return try JSONDecoder().decode(PersistedState.self, from: data)
        } catch {
            // Keep the unreadable file rather than overwriting it with an empty state.
            let backup = url.deletingLastPathComponent().appendingPathComponent("eptt-state.unreadable.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: url, to: backup)
            excludeFromBackup(backup)
            return PersistedState()
        }
    }

    private static let writer = DispatchQueue(label: "app.eptt.store", qos: .utility)

    /// Encodes now (the caller's state is consistent at this moment) and writes on a utility
    /// queue, so the audio and engine queue never waits on the disk. Writes stay in order.
    static func save(_ state: PersistedState) {
        guard !readFailed, let data = try? JSONEncoder().encode(state) else { return }
        writer.async {
            // Readable after first unlock so a push can wake a locked phone and still load contacts.
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            excludeFromBackup(url)
        }
    }

    /// Like `save`, but the file is written when this returns, and it says whether that worked.
    /// For the one case where something is sent that the other side will rely on: the answer to
    /// a key exchange must be on disk first, or a relaunch forgets keys the other phone now uses.
    /// It waits its turn behind the writes already queued, so an older state can't land on top.
    static func saveNow(_ state: PersistedState) -> Bool {
        guard !readFailed, let data = try? JSONEncoder().encode(state) else { return false }
        return writer.sync { () -> Bool in
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                return false
            }
            excludeFromBackup(url)
            return true
        }
    }

    /// The state holds session and group keys: they stay on this device, never in an iCloud or
    /// computer backup (the identity keys they belong to don't restore elsewhere anyway).
    private static func excludeFromBackup(_ file: URL) {
        var file = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }
}

// Tolerant decoding: fields added in later versions fall back to their defaults instead of
// making the whole saved state unreadable.
extension Settings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        displayName = (try? c.decodeIfPresent(String.self, forKey: .displayName)) ?? d.displayName
        nameConfirmed = (try? c.decodeIfPresent(Bool.self, forKey: .nameConfirmed)) ?? d.nameConfirmed
        stunEnabled = try c.decodeIfPresent(Bool.self, forKey: .stunEnabled) ?? d.stunEnabled
        staticCandidates = try c.decodeIfPresent([String].self, forKey: .staticCandidates) ?? d.staticCandidates
        playOnWatch = try c.decodeIfPresent(Bool.self, forKey: .playOnWatch) ?? d.playOnWatch
        relayEnabled = try c.decodeIfPresent(Bool.self, forKey: .relayEnabled) ?? d.relayEnabled
        standaloneWatch = try c.decodeIfPresent(Bool.self, forKey: .standaloneWatch) ?? d.standaloneWatch
        deepChirp = try c.decodeIfPresent(Bool.self, forKey: .deepChirp) ?? d.deepChirp
        rogerBeep = try c.decodeIfPresent(Bool.self, forKey: .rogerBeep) ?? d.rogerBeep
        liveWaveform = (try? c.decodeIfPresent(Bool.self, forKey: .liveWaveform)) ?? d.liveWaveform
        allowReplay = (try? c.decodeIfPresent(Bool.self, forKey: .allowReplay)) ?? d.allowReplay
        quietUntil = try? c.decodeIfPresent(Date.self, forKey: .quietUntil)
        priorityContacts = (try? c.decodeIfPresent([IdentityID].self, forKey: .priorityContacts)) ?? []
        selectedChannel = try c.decodeIfPresent(ChannelID.self, forKey: .selectedChannel)
        talkLayout = (try? c.decodeIfPresent(TalkLayout.self, forKey: .talkLayout)) ?? d.talkLayout
        pinnedChannels = (try? c.decodeIfPresent([ChannelID].self, forKey: .pinnedChannels)) ?? []
    }
}

/// The Talk screen's four layouts for keeping track of many conversations.
enum TalkLayout: String, Codable, CaseIterable, Identifiable {
    /// The original Talk screen: the selected channel and the orb.
    case classic
    /// The selected channel, with a row of recent channels to switch to.
    case strip
    /// A live log of every key-up; tap one to talk back.
    case log
    /// Every channel is its own hold-to-talk tile.
    case board
    /// Three pinned channels, and a reply window for anyone else who talks to you.
    case pinned

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return "Classic"
        case .strip: return "Recent strip"
        case .log: return "Radio log"
        case .board: return "Talk board"
        case .pinned: return "Pinned + reply"
        }
    }

    var summary: String {
        switch self {
        case .classic: return "Your channel and the talk button, nothing else."
        case .strip: return "Your channel, plus a row of recent ones to tap."
        case .log: return "A live log of every key-up. Tap one to talk back."
        case .board: return "Every channel is its own hold-to-talk tile."
        case .pinned: return "Three pinned channels. Anyone else who talks to you gets a few seconds to reply."
        }
    }
}

extension PersistedState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Field by field, and element by element for lists: one unreadable entry must never cost
        // the user their contacts or name.
        settings = (try? c.decodeIfPresent(Settings.self, forKey: .settings)) ?? Settings()
        contacts = (try? c.decodeIfPresent(Lossy<Contact>.self, forKey: .contacts))?.items ?? []
        channels = (try? c.decodeIfPresent(Lossy<Channel>.self, forKey: .channels))?.items ?? []
        pttToken = try? c.decodeIfPresent(Data.self, forKey: .pttToken)
        deviceToken = try? c.decodeIfPresent(Data.self, forKey: .deviceToken)
        relayMailbox = try? c.decodeIfPresent(Data.self, forKey: .relayMailbox)
        watchToken = try? c.decodeIfPresent(Data.self, forKey: .watchToken)
        watchPrimary = (try? c.decodeIfPresent(Bool.self, forKey: .watchPrimary)) ?? false
        lastPhoneClaim = try? c.decodeIfPresent(Date.self, forKey: .lastPhoneClaim)
        relayUploads = (try? c.decodeIfPresent([String: Date].self, forKey: .relayUploads)) ?? [:]
        transfers = (try? c.decodeIfPresent(Lossy<TransferRecord>.self, forKey: .transfers))?.items ?? []
        joinCodes = (try? c.decodeIfPresent([Data].self, forKey: .joinCodes)) ?? []
        pendingJoins = (try? c.decodeIfPresent([Data].self, forKey: .pendingJoins)) ?? []
        deniedJoins = (try? c.decodeIfPresent([Data].self, forKey: .deniedJoins)) ?? []
        peerQuiet = (try? c.decodeIfPresent([PeerQuiet].self, forKey: .peerQuiet)) ?? []
        leftGroups = (try? c.decodeIfPresent([ChannelID].self, forKey: .leftGroups)) ?? []
        blocked = (try? c.decodeIfPresent(Lossy<BlockedPerson>.self, forKey: .blocked))?.items ?? []
        linkResets = (try? c.decodeIfPresent(Lossy<LinkResets>.self, forKey: .linkResets))?.items ?? []
        pads = (try? c.decodeIfPresent(Lossy<PadRecord>.self, forKey: .pads))?.items ?? []
    }
}

/// Decodes an array, skipping elements that don't decode instead of failing the whole array.
private struct Lossy<Element: Decodable>: Decodable {
    var items: [Element] = []

    /// Consumes one element of any shape, so the loop always moves on.
    private struct Skip: Decodable {
        init(from decoder: Decoder) throws {}
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        while !container.isAtEnd {
            if let item = try? container.decode(Element.self) {
                items.append(item)
            } else {
                _ = try? container.decode(Skip.self)
            }
        }
    }
}
