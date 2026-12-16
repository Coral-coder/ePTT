import AVFoundation
import AudioToolbox
import Foundation
import MultipeerConnectivity
import Network
import UIKit
import UserNotifications
import os
import EPTTCore

/// What the UI renders. Published to the main thread after every state change.
struct EngineSnapshot {
    enum Talk: Equatable {
        case idle
        case transmitting(ChannelID)
        case receiving(ChannelID, talker: String)
    }

    var contacts: [Contact] = []
    var channels: [Channel] = []
    var settings = Settings()
    var talk: Talk = .idle
    var onlinePeers: Set<IdentityID> = []
    /// The Apple Watch has taken over; this phone is standing by.
    var usingWatch = false
    var lastPhoneClaim: Date?
    var candidates: [Candidate] = []
    var pushToTalkAvailable = false
    var wakeAvailable = false
    var localIdentity: PublicIdentity?
    var transfers: [TransferRecord] = []
    var relayAvailable = false
    var relayAlerts = ""
    var lastWakeSent: String?
    /// Whether PushToTalk gave us a token that others can wake us with.
    var hasPushToken = false
    var lastWakeReceived: Date?
    var lastRelayAlert: Date?
    /// How the transmission being received reached us.
    var receivingRoute: Route?
    /// The path each connected contact is reachable on right now.
    var peerRoutes: [IdentityID: Route] = [:]
    /// The last message received, when its talker allowed replay and it is under an hour old.
    var replayable: ReplayableInfo?
    /// Messages held by Do Not Disturb, oldest first.
    var held: [RelayInbox.Held] = []
    /// Playing held messages one after another.
    var playingHeld = false
    /// Contacts on Do Not Disturb, and whether we break through for them.
    var peerQuiet: [IdentityID: Bool] = [:]
    /// Talk groups we asked to join, still waiting for the inviter to let us in.
    var pendingJoins: [PendingJoin] = []
    /// People who scanned our group codes, waiting for us to let them in or not.
    var joinRequests: [JoinRequest] = []
    /// Settings › Blocked people.
    var blocked: [BlockedPerson] = []
    /// Recent link events per contact (key exchange, drops), newest last, for the contact page.
    var linkLog: [IdentityID: [String]] = [:]
    /// Contacts who reset our secure link from their side: how often, and when last.
    var linkResets: [IdentityID: LinkResets] = [:]
    /// One-time pads (docs/PADLINK.md), by contact: flags and counts, never pad bytes. A
    /// contact that is not here has no pad.
    var pad: [IdentityID: PadStatus] = [:]
    /// Pad-sealed texts that were opened (or could not be), not yet dismissed, oldest first.
    /// In memory only.
    var padMessages: [PadMessage] = []
    /// Pad-sealed texts kept but not opened yet: they are opened when the app is on screen.
    var padWaiting = 0
}

/// What the UI may know about one contact's one-time pad. No secrets.
struct PadStatus: Equatable {
    /// This phone holds pad blocks for the contact.
    var hasPad = false
    /// The contact is flagged as having a pad, but no readable pad is on this phone.
    var lost = false
    /// docs/PADLINK.md §7.3: the link starts and restarts only through the pad.
    var established = false
    /// The session is pad-seeded (§7.1).
    var seeded = false
    /// Blocks held.
    var blocks = 0
    /// Fresh link cells this phone may still take: restarts it can start.
    var restartsLeft = 0
    /// Fresh text cells this phone may still take: pad texts it can send.
    var messagesLeft = 0
    /// Restarts without the pad from their phone that were refused, and when last.
    var refusedRestarts = 0
    var refusedAt: Date?
    /// We hold no pad, but they sent pad fields: their phone still has one.
    var peerHoldsPad = false
    /// When the first block was stored.
    var made: Date?
}

/// One pad-sealed text that was opened, or could not be. Kept in memory only: never logged,
/// written to disk, put in a notification or sent to the Apple Watch.
struct PadMessage: Identifiable, Equatable {
    /// The message ID as hex.
    let id: String
    let from: IdentityID
    let name: String
    /// Nil when it could not be opened.
    let text: String?
    /// The send time (authenticated by the pad when `text` is not nil).
    let sent: Date
}

/// What became of a pad text the user asked to send. Anything but `sent`: nothing left the phone.
enum PadSendResult: Equatable { case sent, tooLong, empty, noCells, linkNotReady, noRoute, failed }

/// Where an optical pad exchange starts for a contact (docs/PADLINK.md §5.2 rule 1, §5.1 floor).
struct PadExchangeStart: Equatable {
    let startRound: UInt16
    let floor: UInt16
}

struct JoinRequest: Identifiable, Equatable {
    /// Group ID + requester identity ID.
    var id: Data
    var group: String
    var name: String
    /// Contacts of ours already in the group.
    var members: [String]
}

struct PendingJoin: Identifiable, Equatable {
    var id: ChannelID
    var group: String
    var inviter: String
}

struct ReplayableInfo: Equatable {
    var talker: String
    var seconds: Double
    var date: Date
    var expires: Date { date.addingTimeInterval(RelayInbox.replayLifetime) }
}

/// Where a peer was last heard: a UDP endpoint or a MultipeerConnectivity peer.
enum PeerPath: Hashable {
    case udp(NWEndpoint)
    case nearby(MCPeerID)
}

enum EngineEvent {
    case busy
    case preempted
    case callAlert(from: String, text: String?)
    case joinedGroup(String)
    case unreachable(String)
    case message(String)
    /// How the transmission we just finished was delivered, one leg per recipient.
    case delivery([TransferRecord.Leg])
}

/// The walkie-talkie itself: owns identity, contacts, channels, networking, audio and the
/// PushToTalk integration. All mutable state is confined to `queue`.
final class PTTEngine {
    static let maxBurstDuration: TimeInterval = 60   // like Nextel, a stuck key times out
    static let linkFreshness: TimeInterval = 30
    /// After pressing talk, how long a live member has to answer before we treat them as gone
    /// and wake them by push instead.
    static let liveCheckDelay: TimeInterval = 1.2
    /// After a message ends, how long we wait for receipts before relaying it to anyone silent.
    static let receiptWait: TimeInterval = 1.5
    /// A receipt later than this after the message ended doesn't beep.
    static let deliveredBeepWindow: TimeInterval = 5
    static let framesPerPacket = 3

    var onSnapshot: ((EngineSnapshot) -> Void)?
    var onEvent: ((EngineEvent) -> Void)?
    /// Decoded playback audio for the watch (mono Int16 16 kHz), when forwarding is enabled.
    var onWatchAudio: ((Data) -> Void)?
    /// Identity, contacts and keys for a standalone watch; called when they change.
    /// The watch's copy, already JSON-encoded on the engine queue (it can be a few hundred KB).
    var onWatchSync: ((Data) -> Void)?
    private var lastWatchSync: WatchSync?

    let queue = DispatchQueue(label: "app.eptt.engine", qos: .userInteractive)
    private let log = Logger(subsystem: "app.eptt", category: "engine")

    private let identity: LocalIdentity
    private var state: PersistedState
    /// The one-time pads (docs/PADLINK.md §6.1). Only this queue reads or writes them.
    private let vault: PadVault
    /// Session prekeys for forward secrecy. A class so the packet processor can read the
    /// current store through a closure without capturing `self` during init.
    private final class PrekeyBox {
        var store = PrekeyKeychain.load()
        var signed: SignedPrekey?
        /// One-time prekeys we've handed to contacts (protocol 2, §3.2).
        var oneTime = OneTimeKeyKeychain.load()
    }
    private let prekeys = PrekeyBox()
    private var processor: PacketProcessor
    private let builder: PacketBuilder
    private var floor: FloorControl
    private let transport: UDPTransport
    /// Bluetooth + peer-to-peer Wi-Fi (MultipeerConnectivity) for phones with no network at all.
    private let nearby: NearbyTransport
    private let audio = AudioEngine()
    let ptt = PushToTalkManager()
    private var apns = APNsClient.fromBundle() ?? APNsClient.fromKeychain()
    private let relay = CloudRelay()
    /// Relayed bursts waiting to be played, oldest first (record name, sealed packets).
    private var relayQueue: [(record: String, packets: [Data])] = []
    private var relayRecordsSeen: Set<String> = []
    private var relayFetchInFlight = false
    private var relayRefetchPending = false
    /// Relay records this process queued for playback itself.
    private var relayPlayed: Set<String> = []
    private var isForeground = false
    private var lastInboxSnapshot: WatchSync?
    private var lastRelayFetch = Date.distantPast
    private var subscribedTags: [String] = []
    /// Whether iCloud will alert us to relayed messages (shown in Settings › Status).
    private var relayAlerts = "Not set up"
    private var lastRelayAlert: Date?
    private let bundlesPushKey = APNsClient.fromBundle() != nil

    // Derived lookups, rebuilt whenever contacts or channels change.
    private var contactsBySender: [SenderID: Int] = [:]
    private var channelIndex: [ChannelID: Int] = [:]
    /// Blocked people, as the sender ID their packets carry.
    private var blockedSenders: Set<SenderID> = []

    private struct PeerLink {
        var endpoint: PeerPath
        var lastHeard: Date
    }
    private var links: [SenderID: PeerLink] = [:]
    /// Our last message: who we sent it to directly, and when it ended. The first receipt from
    /// one of them within `deliveredBeepWindow` gets a single beep.
    private var receiptWatch: (burst: MessageID, endedAt: Date, members: Set<SenderID>)?
    /// Peers whose HELLOs say they send receipts (older builds don't, so we don't wait for them).
    private var receiptSenders: Set<SenderID> = []
    /// When each peer last sent a receipt, or an away HELLO (it only sends that when idle, so
    /// after a message it counts as having heard it).
    private var lastReceipt: [SenderID: Date] = [:]
    /// The last path each peer was heard on; kept after a link is dropped, for the Activity log.
    private var lastPath: [SenderID: PeerPath] = [:]

    private struct Transmission {
        let channel: Channel
        let burst: MessageID
        /// Random per-burst key; forgotten when the burst ends (forward secrecy).
        let burstKey: Data
        let startPacket: Data
        var backlog: BurstBacklog
        var pending: [Data] = []
        var nextFrameIndex: UInt32 = 0
        /// Members that have the backlog and now get live packets.
        var delivered: Set<SenderID> = []
        var woken: Set<SenderID> = []
        /// The burst's WAKE, sealed once: every copy (each member, each retry) must be these
        /// same bytes, because the nonce is fixed by the burst ID and seq 0.
        var wakePacket: Data?
        var lastStartResend = Date()
        let startedAt = Date()
        /// Members left out because our session with them isn't post-quantum yet (or we have no
        /// key of theirs to seal to). Nothing is sent to them, not even through the relay.
        var unsecured: [String] = []
        /// Those of `unsecured` whose link is held back until the one-time pad is mixed in.
        var padHeld: Set<String> = []
    }
    private var tx: Transmission?
    /// Channel requested from our UI while we wait for PushToTalk to grant the transmission.
    private var pendingPress: ChannelID?
    /// The talk button is held but nobody on the channel has a secure link yet: a steady tone
    /// plays instead of the chirp, nothing is sent, and it ends when the button is released.
    private var heldWithoutLink = false

    private struct Reception {
        let channel: Channel
        let burst: MessageID
        let sender: SenderID
        let talker: String
        let route: Route
        var framesPlayed = 0
        var frameMilliseconds = 20
        var jitter = JitterBuffer()
        /// BURST_END arrived: play out what is buffered, then stop.
        var draining = false
        /// Draining ends by this time whatever the end packet claimed (a hostile or broken
        /// frame count must not keep the receiver busy forever).
        var drainDeadline: Date?
        var codec: VoiceCodecID = .opus
        var sampleRate: UInt32 = 48_000
        /// The talker allowed replay: keep the frames as played (nil = lost).
        var allowsReplay = false
        var recorded: [Data?] = []
        /// Playing back the last message rather than receiving one.
        var isReplay = false
        /// Replaying decoded audio (a message a notification played) instead of frames.
        var pcm: [AVAudioPCMBuffer]?
        var pcmEnds: Date?
        /// Do Not Disturb: record silently instead of playing, and keep it for later.
        var held = false
        /// Playing this held message; delete it once it has played to the end.
        var heldID: String?
        /// The receive tone is still to play: it goes right before the first audio, not when the
        /// start arrives (after a wake, the start can land seconds before the voice does).
        var toneDue = false
    }
    private var rx: Reception?
    /// Held messages still to play in this run ("play held").
    private var heldQueue: [RelayInbox.Held] = []
    /// Do Not Disturb ended: play what was held as soon as we're on screen.
    private var heldAutoplayPending = false
    private var wasQuiet = false
    private var playoutTimer: DispatchSourceTimer?
    private var earlyVoice = ExpiringQueue<MessageID, (UInt32, [Data])>()
    /// Burst packets that arrived before their BURST_START could be opened.
    private var earlyPackets = ExpiringQueue<MessageID, (Data, PeerPath?)>()

    // Text and picture messages (PROTOCOL.md §7.1): bursts like voice, kept apart from the
    // floor, the talk button and the voice reception, so they never interrupt a conversation.
    /// Ours, being sent: every sealed packet, start to end, kept until delivery is settled.
    fileprivate struct ContentSend {
        let localID: UUID
        let channel: Channel
        let burst: MessageID
        let codec: VoiceCodecID
        let packets: [Data]
        var delivered: Set<SenderID> = []
        var unsecured: [String] = []
        var padHeld: Set<String> = []
        var endedAt = Date()
        var resent = false
        /// Members whose receipt for it came back.
        var confirmed: Set<SenderID> = []
    }
    fileprivate var contentSends: [MessageID: ContentSend] = [:]
    /// Theirs, arriving: chunks collected until the item is whole.
    fileprivate struct ContentReception {
        let channel: Channel
        let sender: SenderID
        let codec: VoiceCodecID
        let options: ContentOptions
        var assembly: ContentAssembly
        let route: Route
        let startedAt = Date()
    }
    fileprivate var contentRx: [MessageID: ContentReception] = [:]
    /// Recently completed ones: copies are dropped, and a resend gets its receipt again.
    fileprivate struct ContentDone {
        let sender: SenderID
        let at: Date
        var lastReceipt = Date.distantPast
        var keyForgotten = false
    }
    fileprivate var contentDone: [MessageID: ContentDone] = [:]
    /// When each peer last sent a receipt (not an away HELLO).
    fileprivate var contentReceiptAt: [SenderID: Date] = [:]
    /// Called with every text or picture that arrives, and every change in how ours went.
    var onContent: ((ContentEvent) -> Void)?

    private var audioActive = false
    /// Set when a wake push was accepted; cleared when its burst arrives.
    private var pendingWake: (talker: String, deadline: Date)?
    private var housekeepingTimer: DispatchSourceTimer?
    private var lastKeepalive = Date.distantPast

    init() {
        identity = IdentityKeychain.loadOrCreate()
        state = Store.load()
        // Pads are loaded once, here. Before the phone's first unlock neither our keys nor our
        // state can be read, and then the vault only looks: it makes and deletes nothing.
        vault = PadVault(mayCreate: !IdentityKeychain.unavailable && !Store.readFailed)
        let box = prekeys
        processor = PacketProcessor(local: identity, agreement: identity.keyAgreement(prekeys: { box.store },
                                                                                      oneTimeKeys: { box.oneTime }))
        builder = PacketBuilder(local: identity)
        floor = FloorControl(localSender: identity.senderID)
        transport = UDPTransport(queue: queue)
        nearby = NearbyTransport(queue: queue)
        // The name the user chose is also kept in the Keychain, so nothing can reset it.
        if let saved = NameKeychain.load() {
            if state.settings.displayName != saved || !state.settings.nameConfirmed {
                state.settings.displayName = saved
                state.settings.nameConfirmed = true
                Store.save(state)
            }
        } else if state.settings.nameConfirmed, !state.settings.displayName.isEmpty {
            NameKeychain.save(state.settings.displayName)
        }
        if state.relayMailbox == nil {
            state.relayMailbox = .random(count: 16)
            Store.save(state)
        }
        migrateToProtocol2()
        Store.save(state)
        rebuildIndexes()
        rotatePrekeysIfNeeded()
    }

    /// Protocol 2: every direct channel runs a pairwise session ratchet. Channels saved by older
    /// builds get a fresh session at epoch 0; the first post-quantum exchange runs as soon as
    /// the contact is reachable, and nothing with content is sent before it completes.
    private func migrateToProtocol2() {
        var changed = false
        for i in state.channels.indices where state.channels[i].kind == .direct && state.channels[i].session == nil {
            guard let member = state.channels[i].members.first,
                  let contact = state.contacts.first(where: { $0.id == member }),
                  var fresh = try? Channel.direct(local: identity, peer: contact.identity,
                                                  name: state.channels[i].name) else { continue }
            fresh.isMonitored = state.channels[i].isMonitored
            state.channels[i] = fresh
            changed = true
        }
        if changed { Store.save(state) }
    }

    /// Creates, rotates and expires session prekeys (PROTOCOL.md §3.1). Returns true on change.
    @discardableResult
    private func rotatePrekeysIfNeeded() -> Bool {
        let changed = prekeys.store.rotateIfNeeded()
        if changed || prekeys.signed == nil {
            prekeys.signed = try? prekeys.store.current(signedBy: identity)
        }
        if changed {
            PrekeyKeychain.save(prekeys.store)
            if onWatchSync != nil { syncWatch() }
            syncInbox()
        }
        return changed
    }

    // MARK: - Lifecycle

    /// ML-KEM-1024 checked against known answers on this device's own backend, once, on the
    /// engine queue (at `start`, or at the first key exchange if one comes before). If it fails,
    /// no key exchange is started or answered, so nothing new can be sent: content needs a
    /// post-quantum link, and this device can't be trusted to make one.
    private lazy var kemWorks: Bool = PQKEM.selfTest()
    static let selfTestFailed = "Encryption self-test failed on this device. NXTPTT can't set up secure links. "
        + "Update iOS, then open NXTPTT again."

    func start() {
        // Launched before the phone's first unlock: our keys and saved state can't be read yet.
        // Stay dormant rather than run as a stranger (the next launch loads everything).
        guard !IdentityKeychain.unavailable, !Store.readFailed else {
            log.error("Protected data unavailable at launch; not starting")
            return
        }
        wirePushToTalk()
        queue.async { [self] in
            audio.onEncodedFrame = { [weak self] frame in
                self?.queue.async { self?.appendCapturedFrame(frame) }
            }
            audio.onPlaybackPCM16k = { [weak self] pcm in
                guard let self, self.state.settings.playOnWatch else { return }
                self.onWatchAudio?(pcm)
            }
            transport.onPacket = { [weak self] data, endpoint in self?.handleDatagram(data, from: .udp(endpoint)) }
            transport.onPeerDiscovered = { [weak self] endpoint in self?.helloEveryone(at: .udp(endpoint)) }
            nearby.onPacket = { [weak self] data, peer in self?.handleDatagram(data, from: .nearby(peer)) }
            nearby.onPeerConnected = { [weak self] peer in self?.helloEveryone(at: .nearby(peer)) }
            // Nearby (Bluetooth / peer-to-peer Wi-Fi) runs only on screen: `resume` starts it.
            transport.onCandidatesChanged = { [weak self] _ in self?.announceReachability() }
            applyTransportSettings()
            // Before anything can be sent or answered: every pad in step with its session
            // (PADLINK.md §6.3, "at launch"), and every pad that is big enough established.
            for contact in state.contacts {
                reconcilePad(contact.id)
                establishIfReady(contact)
            }
            transport.start()
            startHousekeeping()
            syncInbox()
            refreshRelaySubscription()
            fetchRelay()
            purgeExpiredRelayUploads()
            publish()
            if !kemWorks { log.error("ML-KEM-1024 self-test failed: key exchanges are off") }
        }
        Task { await ptt.setUp(); queue.async { self.publish() } }
    }

    /// Called when the app returns to the foreground: sockets may have been torn down.
    func resume() {
        queue.async { [self] in
            transport.start()
            nearby.start()
            announceReachability()
            refreshRelaySubscription()   // mailbox tags rotate daily
            fetchRelay()
            // Get the link up with whoever we're likely to talk to next.
            if let id = state.settings.selectedChannel, let selected = channel(id) { warmUp(selected) }
            // Requests that came in a push while the app wasn't running (someone joining a group).
            for packet in RelayInbox.takePushed() { handleDatagram(packet, from: nil, relayed: true) }
            takeOneTimeKeysUsedElsewhere()
            retryJoins(loud: false)
            openKeptPadTexts(cameToScreen: true)
        }
    }

    private func startHousekeeping() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.housekeeping() }
        timer.resume()
        housekeepingTimer = timer
        housekeepingFast = true
    }

    private var housekeepingFast = false

    /// Four times a second on screen or while talking, listening or waiting on a wake; every
    /// 2 s otherwise (in the background), so the phone can stay asleep between ticks.
    private func adjustHousekeepingRate() {
        let fast = isForeground || tx != nil || rx != nil || pendingWake != nil || heldWithoutLink
        guard fast != housekeepingFast, let timer = housekeepingTimer else { return }
        housekeepingFast = fast
        if fast {
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        } else {
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .seconds(1))
        }
    }

    private func housekeeping() {
        let now = Date()
        adjustHousekeepingRate()
        if isQuiet != wasQuiet { quietChanged() }   // a timed Do Not Disturb ran out
        apply(floor.tick(now: now))
        // Links go stale silently (nothing arrives), so re-check who is online on every tick;
        // otherwise the UI keeps showing a peer "on the grid" after the path has died.
        publishIfOnlineChanged()
        if !state.pendingJoins.isEmpty, now.timeIntervalSince(lastJoinRetry) > joinRetryInterval { retryJoins(loud: false) }

        if var t = tx {
            if now.timeIntervalSince(t.lastStartResend) >= 0.5 {
                t.lastStartResend = now
                tx = t
                send(t.startPacket, to: t.delivered)
            }
            if now.timeIntervalSince(t.startedAt) > PTTEngine.maxBurstDuration { releaseTalk() }
        }

        if let wake = pendingWake {
            if now > wake.deadline {
                pendingWake = nil
                if rx == nil { ptt.setActiveRemoteParticipant(nil) }
                emit(.unreachable(wake.talker))
            } else if rx == nil, now.timeIntervalSince(lastRelayFetch) >= 2 {
                fetchRelay(force: true)   // woken but not connected: watch the relay
            }
        }

        if isLingering, now > lingerUntil, tx == nil, rx == nil { endLinger(sayAway: true) }

        if now.timeIntervalSince(lastKeepalive) >= 15 {
            lastKeepalive = now
            // Not from the background: we told peers we're away, and a keep-alive would re-link us
            // just before iOS freezes our sockets.
            if (isForeground || isLingering || tx != nil || rx != nil) && !state.watchPrimary {
                for (sender, link) in links where now.timeIntervalSince(link.lastHeard) < 120 {
                    if let contact = self.contact(sender) { sendHello(to: contact, endpoints: [link.endpoint]) }
                }
            }
            earlyVoice.expire(now: now)
            earlyPackets.expire(now: now)
            expireContent(now: now)
            if rotatePrekeysIfNeeded() { announceReachability() }
            takeOneTimeKeysUsedElsewhere()
            if prekeys.oneTime.purge(now: now) { saveOneTimeKeys() }
            var expired = false
            for i in state.channels.indices {
                guard var session = state.channels[i].session else { continue }
                let before = session
                session.expire(now: now)
                if session != before { state.channels[i].apply(session: session); expired = true }
            }
            if expired { save() }
            // An offer that just expired may have held a link cell of a one-time pad, and a pad
            // write that failed earlier is tried again (PADLINK.md §6.3).
            tidyPads()
            // Rekeys start only on screen: a rekey wakes the other phone, and one started from the
            // background could keep two phones waking each other.
            if isForeground {
                for contact in state.contacts { rekeyIfDue(contact, now: now) }
                // One the notification extension kept while the app was already on screen.
                openKeptPadTexts(cameToScreen: false)
            }
            if now.timeIntervalSince(lastRelayFetch) >= 60 {
                fetchRelay()
                refreshRelaySubscription()
                purgeExpiredRelayUploads()
                // Decoded audio and replay copies don't outlive their purpose.
                RelayInbox.purgeOldSounds()
                RelayInbox.purgeExpiredReplay()
            }
            publishIfOnlineChanged()
        }
    }

    // MARK: - PushToTalk wiring

    private func wirePushToTalk() {
        ptt.onJoined = { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.ptt.setDescriptorName(self.selectedChannel?.name ?? "NXTPTT")
                self.ptt.setServiceStatus(.ready)
                self.publish()
            }
        }
        ptt.onPushToken = { [weak self] token in
            self?.queue.async {
                guard let self, self.state.pttToken != token else { return }
                self.state.pttToken = token
                self.save()
                self.announceReachability()
            }
        }
        ptt.onBeginTransmitting = { [weak self] fromSystemUI in
            self?.queue.async {
                guard let self else { return }
                // Our own request, but the button was already let go (a quick tap): don't open
                // the microphone with nobody holding it.
                if !fromSystemUI && self.pendingPress == nil {
                    self.ptt.stopTransmitting()
                    return
                }
                let channel = self.pendingPress ?? self.state.settings.selectedChannel
                self.pendingPress = nil
                guard let channel, self.beginBurst(on: channel) || self.heldWithoutLink else {
                    self.ptt.stopTransmitting()
                    return
                }
            }
        }
        ptt.onEndTransmitting = { [weak self] in
            self?.queue.async {
                guard let self else { return }
                if self.heldWithoutLink {   // released from the system UI
                    self.heldWithoutLink = false
                    self.audio.stopHoldTone()
                }
                self.endBurst()
            }
        }
        ptt.onTransmitFailed = { [weak self] _ in self?.queue.async { self?.pendingPress = nil } }
        ptt.onAudioActivated = { [weak self] _ in self?.queue.async { self?.audioDidActivate() } }
        ptt.onAudioDeactivated = { [weak self] in
            self?.queue.async {
                guard let self else { return }
                self.audioActive = false
                self.audio.stop()
            }
        }
        ptt.onIncomingPush = { [weak self] payload in
            guard let self else { return nil }
            // iOS needs an answer right away. The engine queue may be busy (at launch it is
            // starting sockets, which can block for seconds), so wait for it only briefly; if it
            // doesn't answer in time, show a placeholder and fill in the name when it does.
            let done = DispatchSemaphore(value: 0)
            let answer = WakeAnswer()
            self.queue.async {
                let name = self.handleWakePush(payload)
                let late = answer.finish(name)
                done.signal()
                if late, let name { self.ptt.setActiveRemoteParticipant(name) }
            }
            if done.wait(timeout: .now() + 1.5) == .timedOut {
                let result = answer.timeOut()
                return result.finished ? result.name : nil
            }
            return answer.name
        }
    }

    private func audioDidActivate() {
        audioActive = true
        do {
            if !audio.isRunning { try audio.start() }
        } catch {
            log.error("Audio engine failed to start: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Starting the engine enables voice processing, which can move output to the earpiece.
        AudioEngine.routeToSpeakerIfNeeded()
        if heldWithoutLink {
            audio.startHoldTone()
        } else if tx != nil {
            audio.play(.talkPermit)
            audio.startCapture()
        } else if rx != nil, rx?.pcm == nil, rx?.isReplay == false {
            rx?.toneDue = true   // played by playoutTick once there's voice to follow it
        } else if rx != nil {
            playIncomingTone()
        }
    }

    /// Without PushToTalk (unavailable or not joined yet): run our own audio session for a burst.
    private func startManualAudio() {
        do {
            try AudioEngine.activateSessionManually()
            audioActive = true
            if !audio.isRunning { try audio.start() }
            AudioEngine.routeToSpeakerIfNeeded()
        } catch {
            log.error("Manual audio session failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private var usesPushToTalk: Bool { ptt.isAvailable && ptt.isJoined }

    // MARK: - Talking

    /// Keys up on `target`, or on the selected channel. A target (a board tile, a reply) doesn't
    /// change the selection.
    func pressTalk(on target: ChannelID? = nil) {
        queue.async { [self] in
            if state.watchPrimary { takeOverNow() }
            guard let channel = target ?? state.settings.selectedChannel, channelIndex[channel] != nil else {
                emit(.message("Pick a channel first"))
                return
            }
            if usesPushToTalk {
                pendingPress = channel
                ptt.requestBeginTransmitting()   // continues in onBeginTransmitting
            } else if beginBurst(on: channel) {
                if !audioActive { startManualAudio() }
                audio.play(.talkPermit)
                audio.startCapture()
            } else if heldWithoutLink {
                if !audioActive { startManualAudio() }
                audio.startHoldTone()
            }
        }
    }

    func releaseTalk() {
        queue.async { [self] in
            let requested = pendingPress != nil
            pendingPress = nil
            if heldWithoutLink {
                heldWithoutLink = false
                audio.stopHoldTone()
                if usesPushToTalk {
                    ptt.stopTransmitting()
                } else if rx == nil {
                    queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        guard let self, self.tx == nil, self.rx == nil, !self.heldWithoutLink else { return }
                        self.audio.stop()
                        self.audioActive = false
                    }
                }
                return
            }
            guard tx != nil else {
                // Released before iOS granted the transmission: withdraw the request.
                if requested, usesPushToTalk { ptt.stopTransmitting() }
                return
            }
            if usesPushToTalk { ptt.stopTransmitting() } else { endBurst() }
        }
    }

    /// Talk from the Apple Watch. The watch's microphone audio arrives over WatchConnectivity
    /// (injectWatchAudio), so the phone only seals and sends it; it doesn't need a PushToTalk
    /// transmission, which iOS won't start while NXTPTT is in the background.
    private var watchTalking = false

    func pressTalkFromWatch() {
        queue.async { [self] in
            guard tx == nil, let channel = state.settings.selectedChannel, channelIndex[channel] != nil else { return }
            if beginBurst(on: channel) {
                watchTalking = true
                audio.startCapture()
            }
        }
    }

    func releaseTalkFromWatch() {
        queue.async { [self] in
            guard watchTalking else { return }
            watchTalking = false
            endBurst()
        }
    }

    /// Returns false (after playing the busy tone) when the floor is not ours.
    private func beginBurst(on channelID: ChannelID) -> Bool {
        guard tx == nil else { return true }
        apply(floor.pressTalk(on: channelID))
        return tx != nil
    }

    private func startTransmission(channelID: ChannelID, burst: MessageID, timestamp: UInt64) {
        guard var channel = self.channel(channelID) else { return }
        do {
            // Seal a fresh burst key to each member: one of their one-time keys (else their signed
            // prekey), mixed with our post-quantum session secret with them. Members whose
            // session hasn't completed a post-quantum exchange get nothing at all.
            var targets: [SealTarget] = []
            var secured: [IdentityID] = []
            var unsecured: [String] = []
            var padHeld: Set<String> = []
            var reasons: [String] = []
            for member in channel.members {
                guard let i = contactsBySender[member.senderID] else { continue }
                if let target = sealTarget(forContactAt: i) {
                    targets.append(target)
                    secured.append(member)
                } else {
                    unsecured.append(state.contacts[i].name)
                    if padHolds(state.contacts[i].id) { padHeld.insert(state.contacts[i].name) }
                    let reason = securingReason(state.contacts[i])
                    reasons.append(reason)
                    noteLink(state.contacts[i].id, "press: can't send yet, \(reason)")
                    rekeyIfDue(state.contacts[i])
                }
            }
            guard !targets.isEmpty else {
                emit(.message("Can't send yet: " + reasons.joined(separator: "; ")))
                _ = floor.releaseTalk()
                // Hold the steady "no link" tone until the button is released (with PushToTalk the
                // audio session comes up shortly, see audioDidActivate).
                heldWithoutLink = true
                if audioActive { audio.startHoldTone() }
                return
            }
            if !unsecured.isEmpty {
                emit(.message("Not sent to \(unsecured.joined(separator: ", ")) yet: " + reasons.joined(separator: "; ")))
            }
            save()   // one-time keys were used up
            channel.members = secured
            let outgoing = try OutgoingBurst(identity: identity, channelID: channel.id, burstID: burst,
                                             timestamp: timestamp, targets: targets,
                                             codec: audio.captureCodec.codec,
                                             sampleRate: audio.captureCodec.sampleRate,
                                             frameMilliseconds: audio.captureCodec.frameMilliseconds,
                                             allowsReplay: state.settings.allowReplay)
            let packet = try builder.seal(.burstStart, plaintext: outgoing.start.encoded, keys: channel.keys,
                                          messageID: burst)
            var t = Transmission(channel: channel, burst: burst, burstKey: outgoing.burstKey, startPacket: packet,
                                 backlog: BurstBacklog(burst: burst))
            t.unsecured = unsecured
            t.padHeld = padHeld
            t.backlog.append(packet)
            tx = t
            for member in channel.members {
                guard let contact = self.contact(id: member) else { continue }
                if isLinked(contact.senderID), let link = links[contact.senderID] {
                    deliverBacklog(to: contact.senderID)
                    // Make sure they're really there: their app may have gone to the background
                    // since we last heard from them.
                    sendHello(to: contact, replyRequested: true, endpoints: [link.endpoint])
                } else {
                    wake(contact, for: t)
                }
            }
            queue.asyncAfter(deadline: .now() + PTTEngine.liveCheckDelay) { [weak self] in
                self?.dropSilentMembers(of: burst)
            }
            publish()
        } catch {
            log.error("Could not start burst: \(error.localizedDescription, privacy: .public)")
            _ = floor.releaseTalk()
        }
    }

    private func appendCapturedFrame(_ frame: Data) {
        guard var t = tx else { return }
        t.pending.append(frame)
        tx = t
        if t.pending.count >= PTTEngine.framesPerPacket { flushVoice() }
    }

    private func flushVoice() {
        guard var t = tx, !t.pending.isEmpty else { return }
        do {
            let packet = try builder.sealBurst(.voice, plaintext: VoiceBody.encode(t.pending), keys: t.channel.keys,
                                               burstID: t.burst, burstKey: t.burstKey, seq: t.nextFrameIndex,
                                               group: t.channel.kind == .group)
            t.nextFrameIndex += UInt32(t.pending.count)
            t.pending.removeAll()
            t.backlog.append(packet)
            tx = t
            send(packet, to: t.delivered)
        } catch {
            log.error("Voice seal failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func endBurst() {
        guard tx != nil else { return }
        flushVoice()
        guard let t = tx else { return }
        audio.stopCapture()
        if floor.isTransmitting { _ = floor.releaseTalk() }
        tx = nil
        let end = BurstEnd(timestamp: currentTimestamp(), frameCount: t.nextFrameIndex)
        let endPacket = try? builder.sealBurst(.burstEnd, plaintext: end.encoded, keys: t.channel.keys,
                                               burstID: t.burst, burstKey: t.burstKey, seq: t.nextFrameIndex,
                                               group: t.channel.kind == .group)
        if let endPacket {
            // Three copies 40 ms apart; receivers drop the duplicates.
            for i in 0..<3 {
                queue.asyncAfter(deadline: .now() + .milliseconds(40 * i)) { [weak self] in
                    self?.send(endPacket, to: t.delivered)
                }
            }
        }
        // Wait for their end-of-message receipts before deciding who got it directly; anyone
        // silent gets it through the relay.
        let endedAt = Date()
        receiptWatch = t.delivered.isEmpty ? nil : (t.burst, endedAt, t.delivered)
        // Talking from the lock screen, iOS suspends us soon after the transmission ends: ask
        // for time to wait for receipts and upload to the relay.
        let background = UIApplication.shared.beginBackgroundTask(withName: "Deliver message")
        queue.asyncAfter(deadline: .now() + PTTEngine.receiptWait) { [weak self] in
            guard let self else {
                UIApplication.shared.endBackgroundTask(background)
                return
            }
            // Stay reachable for their reply before letting this task go.
            if !self.isForeground { self.startLinger() }
            self.finishOutgoing(t, endPacket: endPacket, endedAt: endedAt) {
                UIApplication.shared.endBackgroundTask(background)
            }
        }
        if !usesPushToTalk && rx == nil {
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.tx == nil, self.rx == nil else { return }
                self.audio.stop()
                self.audioActive = false
            }
        }
        publish()
    }

    /// One beep: the other phone confirmed our message. With PushToTalk, iOS has usually
    /// deactivated our audio by now, so on screen we open a short session of our own; in the
    /// background iOS doesn't let us make a sound outside a PushToTalk transmission.
    private func playDeliveredBeep() {
        guard tx == nil, rx == nil else { return }
        if audioActive {
            audio.play(.delivered)
            return
        }
        // Our audio session is off (PushToTalk shuts it after a transmission). Play the beep as a
        // system sound instead: no session, no microphone, and other audio keeps playing.
        guard isForeground, let url = PTTEngine.deliveredSoundURL() else { return }
        var sound: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(url as CFURL, &sound) == noErr else { return }
        AudioServicesPlaySystemSoundWithCompletion(sound) { AudioServicesDisposeSystemSoundID(sound) }
    }

    /// The delivered beep as a file: the user's own sound if they chose one, else the built-in
    /// tone written once to Caches.
    private static func deliveredSoundURL() -> URL? {
        if let custom = SoundLibrary.customURL(for: .delivered) { return custom }
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let url = caches.appendingPathComponent("delivered-\(Int(ToneSynth.chirpFrequency)).wav")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? ToneSynth.wav(for: .delivered).write(to: url)
        }
        return url
    }

    /// Members we started streaming to but who haven't answered since the burst began (receipt
    /// or probe reply): their app is probably in the background. Stop counting them as live, wake
    /// them by push, and send them the backlog when they come back.
    private func dropSilentMembers(of burst: MessageID) {
        guard let t = tx, t.burst == burst else { return }
        for sender in t.delivered {
            guard let link = links[sender], link.lastHeard < t.startedAt else { continue }
            links[sender] = nil
            tx?.delivered.remove(sender)
            if let contact = self.contact(sender), let current = tx { wake(contact, for: current) }
        }
        publishIfOnlineChanged()
    }

    /// The app is going to the background: tell live peers, so they reach us by push or relay
    /// instead of streaming into sockets iOS is about to freeze. Not while a message is playing
    /// or being sent (PushToTalk keeps us running then).
    func goingToBackground() {
        queue.async { [self] in
            flushSyncs()   // the extension and the watch take over from here: give them the latest
            guard tx == nil, rx == nil else { return }
            startLinger()
        }
    }

    // MARK: - Staying reachable for a while in the background

    /// After going to the background, or after a conversation in the background, the app keeps
    /// its live links up for as long as iOS lets it (it asks for this long; iOS usually allows
    /// about 30 s), so a quick reply goes straight through instead of by push and relay.
    static let lingerWanted: TimeInterval = 60
    private var lingerTask = UIBackgroundTaskIdentifier.invalid
    private var lingerUntil = Date.distantPast
    private var isLingering: Bool { lingerTask != .invalid }

    private func startLinger() {
        guard !isForeground, !state.watchPrimary else { return }
        lingerUntil = Date().addingTimeInterval(PTTEngine.lingerWanted)
        guard lingerTask == .invalid else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "Stay reachable") { [weak self] in
            // iOS is about to suspend us: tell live peers now, so they wake us instead. (The
            // task must end right here, on the main thread, or iOS kills the app.)
            self?.queue.async {
                guard let self, self.lingerTask == task else { return }
                if self.tx == nil, self.rx == nil { self.sayAway() }
                self.lingerTask = .invalid
            }
            UIApplication.shared.endBackgroundTask(task)
        }
        lingerTask = task
        if task == .invalid { sayAway() }
    }

    private func endLinger(sayAway away: Bool) {
        guard lingerTask != .invalid else { return }
        if away, tx == nil, rx == nil { sayAway() }
        let task = lingerTask
        lingerTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    /// Tells live peers we're going quiet, so they reach us by push or relay instead of
    /// streaming into sockets iOS is about to freeze.
    private func sayAway() {
        for (sender, link) in links where isLinked(sender) {
            if let contact = self.contact(sender) { sendHello(to: contact, endpoints: [link.endpoint], away: true) }
        }
    }

    /// Sends the burst so far to a member who just became reachable, then keeps them live.
    private func deliverBacklog(to sender: SenderID) {
        guard var t = tx, !t.delivered.contains(sender),
              t.channel.members.contains(where: { $0.senderID == sender }) else { return }
        for packet in t.backlog.packets { send(packet, to: [sender]) }
        t.delivered.insert(sender)
        tx = t
    }

    private func wake(_ contact: Contact, for t: Transmission) {
        guard !t.woken.contains(contact.senderID) else { return }
        tx?.woken.insert(contact.senderID)
        // Their last known addresses may still work; a HELLO costs nothing.
        sendHello(to: contact, replyRequested: true, endpoints: [], candidates: contact.reachability.candidates)
        if let quiet = state.peerQuiet.first(where: { $0.id == contact.id }), !quiet.breaksThrough {
            // They're on Do Not Disturb: don't light up their phone; it holds the message.
            noteWake(contact, "not sent: they're on Do Not Disturb")
            return
        }
        guard let apns else {
            noteWake(contact, "not sent: this build has no push key")
            return
        }
        guard contact.isWakeable else {
            noteWake(contact, "not sent: no push token from them yet (have them open NXTPTT once while you're connected)")
            return
        }
        let packet: Data
        if let sealed = tx?.wakePacket, tx?.burst == t.burst {
            packet = sealed
        } else {
            let wake = Wake(name: state.settings.displayName, timestamp: currentTimestamp(),
                            candidates: transport.localCandidates)
            guard let sealed = try? builder.seal(.wake, plaintext: wake.encoded, keys: t.channel.keys, messageID: t.burst,
                                                 group: t.channel.kind == .group)
            else { return }
            packet = sealed
            if tx?.burst == t.burst { tx?.wakePacket = sealed }
        }
        noteWake(contact, "sending…")
        guard let wire = shield(packet) else { return }
        apns.sendWake(wire, to: contact) { [weak self] failure in
            self?.queue.async {
                guard let self else { return }
                if let failure {
                    self.noteWake(contact, "failed: \(failure)")
                    self.emit(.message("Couldn't wake \(contact.name): \(failure)"))
                } else {
                    self.noteWake(contact, "accepted by Apple")
                }
            }
        }
    }

    /// What happened to the last wake we tried to send, per contact (Settings › Status, and the
    /// reason on a failed Activity entry).
    private var wakeOutcomes: [SenderID: String] = [:]
    private var lastWakeSent: String?
    private var lastWakeReceived: Date?

    private func noteWake(_ contact: Contact, _ outcome: String) {
        wakeOutcomes[contact.senderID] = outcome
        lastWakeSent = "\(contact.name): \(outcome)"
        publish()
    }

    // MARK: - Call alert

    func sendCallAlert(to contactID: IdentityID, text: String? = nil) {
        queue.async { [self] in
            guard let contact = self.contact(id: contactID), let channel = self.directChannel(for: contactID),
                  let i = contactsBySender[contact.senderID] else { return }
            // Nothing goes out under the classical epoch 0, an alert with no text included (it
            // would carry our name under the static keys, and they'd drop it anyway).
            guard channel.keys.epoch >= 1 else {
                noteLink(contact.id, "call alert: can't send yet, \(securingReason(contact))")
                rekeyIfDue(contact)
                let what = (text ?? "").isEmpty ? "call alert" : "text"
                emit(.message(kemWorks ? "Securing the link with \(contact.name). Send the \(what) again in a moment."
                                       : PTTEngine.selfTestFailed))
                return
            }
            // Nor to a contact whose pad is established while the pad is not yet mixed into the
            // session: until then this link is treated as epoch 0 is (PADLINK.md §7.3 rule 2).
            guard !padHolds(contact.id) else {
                noteLink(contact.id, "call alert: can't send yet, \(securingReason(contact))")
                rekeyIfDue(contact)
                let what = (text ?? "").isEmpty ? "call alert" : "text"
                emit(.message("Securing the link with \(contact.name) with the one-time pad. Send the \(what) again once that is done."))
                return
            }
            let alert = CallAlert(name: state.settings.displayName, timestamp: currentTimestamp(), text: text)
            let messageID = MessageID.random()
            let plaintext: Data
            if let text, !text.isEmpty {
                // Typed text is content: sealed like a burst, so only post-quantum and per message.
                guard let target = sealTarget(forContactAt: i),
                      let sealed = try? alert.encoded(sealingTextFor: target, channelID: channel.id, messageID: messageID)
                else {
                    rekeyIfDue(contact)
                    emit(.message("Securing the link with \(contact.name). Send the text again in a moment."))
                    return
                }
                save()
                plaintext = sealed
            } else {
                plaintext = alert.encoded
            }
            guard let packet = try? builder.seal(.callAlert, plaintext: plaintext, keys: channel.keys,
                                                 messageID: messageID) else { return }
            deliverCallAlert(packet, to: contact)
        }
    }

    /// `what`: how the banners name it. A pad-sealed text goes down exactly these paths, as the
    /// one packet it was sealed into (PADLINK.md §8): it is never sealed a second time.
    private func deliverCallAlert(_ packet: Data, to contact: Contact, what: String = "Call alert") {
            if isLinked(contact.senderID) {
                send(packet, to: [contact.senderID])
                emit(.message("\(what) sent to \(contact.name)"))
                return
            }
            // Not connected: try their last known address, then a push notification (shows at
            // once, with the alert sound), falling back to the relay.
            sendToCandidates(packet, contact.reachability.candidates)
            guard let apns, contact.reachability.apnsDeviceToken != nil else {
                relayCallAlert(packet, to: contact, what: what)
                return
            }
            guard let wire = shield(packet) else { return }
            apns.sendAlert(wire, to: contact) { [weak self] failure in
                self?.queue.async {
                    guard let self else { return }
                    if let failure {
                        self.relayCallAlert(packet, to: contact, pushFailure: failure, what: what)
                    } else {
                        self.emit(.message("\(what) sent to \(contact.name)"))
                    }
                }
            }
    }

    private func relayCallAlert(_ packet: Data, to contact: Contact, pushFailure: String? = nil,
                                what: String = "Call alert") {
            guard let relay, state.settings.relayEnabled, let mailbox = contact.reachability.relayMailbox,
                  let payload = Relay.encode(packets: shieldAll([packet])) else {
                emit(.message("\(what) to \(contact.name) may not arrive: "
                              + (pushFailure.map { "push \($0), and " } ?? "")
                              + "the iCloud relay isn't available"))
                return
            }
            Task { [weak self] in
                do {
                    let name = try await relay.upload(payload: payload, tag: Relay.tag(mailbox: mailbox))
                    self?.queue.async {
                        self?.state.relayUploads[name] = Date().addingTimeInterval(Relay.lifetime)
                        self?.save()
                        self?.emit(.message("\(what) sent to \(contact.name) via iCloud relay"))
                    }
                } catch {
                    self?.emit(.message("\(what) to \(contact.name) failed: \(error.localizedDescription)"))
                }
            }
    }

    // MARK: - Inbound

    /// Entry point for the silent background push that carries a wake acknowledgement.
    func handlePushPacket(_ payload: [AnyHashable: Any]) {
        guard let packet = APNsRequest.packet(fromPayload: payload) else { return }
        queue.async { self.handleDatagram(packet, from: nil) }
    }

    /// A packet as it arrived on the wire: shielded (PROTOCOL.md §6.6). Anything that doesn't
    /// open under a key we hold is dropped.
    private func handleDatagram(_ wire: Data, from endpoint: PeerPath?, relayed: Bool = false) {
        guard let inner = unshield(wire) else { return }
        handleInner(inner, from: endpoint, relayed: relayed)
    }

    private func handleInner(_ data: Data, from endpoint: PeerPath?, relayed: Bool = false) {
        // Someone who scanned one of our group codes: not a contact yet, so not for the processor.
        if (try? PacketHeader(packet: data))?.type == .groupJoin {
            // A push can sit a while before it's seen: allow it the relay's age.
            handleGroupJoin(data, relayed: relayed || endpoint == nil)
            return
        }
        let inbound: InboundPacket
        do {
            inbound = try processor.process(
                data,
                maxAge: relayed ? Relay.lifetime : ReplayGuard.maxClockSkew,
                channelLookup: { [self] in channel($0) },
                memberLookup: { [self] in contact($0)?.identity },
                pairSecret: pairSecrets
            )
        } catch InboundError.incomplete {
            return   // a fragment of a rekey message; the rest is on its way
        } catch InboundError.unknownBurst {
            // VOICE overtook its BURST_START (or the start is still in flight): retry after it lands.
            if !relayed, let header = try? PacketHeader(packet: data) {
                earlyPackets.append((data, endpoint), for: header.messageID)
            }
            return
        } catch InboundError.replay {
            // A retransmitted BURST_START/END keeps a live link fresh, but only on the path we
            // already have: anyone can re-send a captured packet from their own address, and
            // that must never move where we send their audio.
            if let endpoint, let header = try? PacketHeader(packet: data),
               let link = links[header.senderID], link.endpoint == endpoint {
                links[header.senderID]?.lastHeard = Date()
            }
            return
        } catch {
            log.debug("Dropped packet: \(String(describing: error), privacy: .public)")
            if let header = try? PacketHeader(packet: data), let contact = contact(header.senderID) {
                noteLink(contact.id, "dropped \(header.type) e\(header.epoch)\(relayed ? " (relay)" : ""): \(error)")
                // They keep sealing under an epoch we don't hold on our private channel: the two
                // sessions have diverged. After a few in a minute, start over with them.
                if (error as? InboundError) == .unknownEpoch, header.epoch > 0, !relayed,
                   channel(header.channelID)?.kind == .direct {
                    let now = Date()
                    var recent = (unknownEpochDrops[contact.id] ?? []).filter { now.timeIntervalSince($0) < 60 }
                    recent.append(now)
                    unknownEpochDrops[contact.id] = recent
                    if recent.count >= 3 {
                        unknownEpochDrops[contact.id] = nil
                        restartSession(with: contact, reason: "they're sending under epoch \(header.epoch), which we don't have")
                    }
                }
            }
            return
        }

        handleInbound(inbound, from: endpoint, relayed: relayed)
    }

    /// An authenticated message.
    private func handleInbound(_ inbound: InboundPacket, from endpoint: PeerPath?, relayed: Bool) {
        let sender = inbound.header.senderID
        // Blocked: nothing from them, by any path, before anything else happens.
        guard !blockedSenders.contains(sender) else { return }
        let epoch = inbound.header.epoch
        if inbound.channel.kind == .direct, let i = channelIndex[inbound.channel.id],
           var session = state.channels[i].session {
            let wasSending = session.sendEpoch, hadHeard = session.heardEpoch
            // (False for every contact without an established one-time pad.)
            let wasPadHeld = self.contact(sender).map { padHolds($0.id) } ?? false
            // They sealed this under a newer epoch of our session: they hold it, so we switch to it.
            session.peerUsed(epoch: epoch)
            // The newest post-quantum epoch they were heard under: its keys are kept while it
            // stays the newest, and the stuck-peer repair goes by it. Epoch 0 is keyed by the two
            // static keys alone, so it says nothing about which session they hold.
            if epoch >= 1 { session.peerHeard(epoch: epoch) }
            // Saved when one of the two moved, which is once per epoch, not once per packet.
            if session.sendEpoch != wasSending || session.heardEpoch != hadHeard {
                state.channels[i].apply(session: session)
                save()
            }
            if session.sendEpoch != wasSending {
                // Also when this is what made the link pad-seeded: what waited for the pad goes now.
                if let contact = self.contact(sender), wasSending == 0 || (wasPadHeld && !padHolds(contact.id)) {
                    sessionSecured(with: contact)
                }
                noteLink(state.channels[i].members.first, "confirmed: sending under epoch \(session.sendEpoch)")
            }
            // Epoch 0 never changes: whoever learns one static key holds it for good. So once we
            // seal under a post-quantum epoch, epoch 0 carries the key exchange and nothing else:
            // no HELLO or card under it moves their name, addresses, tokens or the live link.
            // (Until then the other side is still at epoch 0 itself, and its HELLOs are how we
            // find it: first contact, after a restart, or while our answer is unconfirmed.)
            if epoch == 0, session.sendEpoch >= 1 {
                switch inbound.message {
                case .pqOffer(let offer):
                    handleRekeyOffer(offer, from: sender)
                case .pqAccept(let accept):
                    handleRekeyAccept(accept, from: sender)
                default:
                    if let contact = self.contact(sender) {
                        noteLinkQuietly(contact.id, kind: "epoch0", "ignored \(inbound.header.type) under epoch 0: "
                                        + "past the first exchange, only a key exchange is accepted there")
                    }
                }
                // If it is them, our confirmation (or our accept) never arrived: confirm again,
                // by the usual paths and straight back to where this came from. Their addresses
                // may have changed since we last believed a HELLO of theirs, and the one that
                // says so is the one just ignored. Replying moves nothing of ours, and only the
                // holder of the new epoch can read it. (If they lost their state instead, their
                // signed offer starts us over, and then there is nothing to confirm.)
                if let contact = self.contact(sender),
                   (channel(inbound.channel.id)?.session?.sendEpoch ?? 0) >= 1 {
                    confirmEpoch(to: contact, alsoAt: endpoint)
                }
                return
            }
        }
        if let endpoint, !state.watchPrimary {
            // An away HELLO must not re-link the peer it's about to drop.
            if case .hello(let hello) = inbound.message, hello.isAway {
                lastPath[sender] = endpoint
            } else {
                noteHeard(sender, at: endpoint)
            }
        }
        if inbound.channel.kind == .direct, let session = channel(inbound.channel.id)?.session,
           let contact = self.contact(sender) {
            // Still under an older epoch than ours: confirm again, or start over if they're stuck.
            let onLink = endpoint.map { links[sender]?.endpoint == $0 } ?? false
            confirmOrRepair(contact, session: session, inbound: inbound, onLink: onLink, relayed: relayed)
        }
        // A one-time key opened this: it's used. Deleted once the message completes.
        if let keyID = inbound.openedKeyID, OneTimeKeyStore.isOneTime(keyID) {
            prekeys.oneTime.markUsed(keyID)
            if case .burstStart = inbound.message {
                oneTimeKeyForBurst[inbound.header.messageID] = keyID
            } else {
                prekeys.oneTime.consume(keyID)
            }
            saveOneTimeKeys()
        }
        // Text and picture messages go their own way, whoever is in charge: the watch doesn't
        // take them, so this phone does.
        if handleContent(inbound, from: endpoint, relayed: relayed) { return }
        // The watch has taken over: no links, no playing, no answering. Other messages (cards,
        // group invites) are still applied.
        if state.watchPrimary {
            switch inbound.message {
            case .callAlert(let alert) where alert.padText != nil:
                // A text sealed with the one-time pad is not for the watch, which does nothing
                // with it: it is kept for this app whoever is in charge (PADLINK.md §8).
                break
            case .hello, .burstStart, .voice, .burstEnd, .wake, .callAlert: return
            default: break
            }
        }

        switch inbound.message {
        case .hello(let hello):
            handleHello(hello, from: sender, endpoint: endpoint)
        case .burstStart(let start):
            defer {
                for (packet, from) in earlyPackets.take(inbound.header.messageID) { handleInner(packet, from: from) }
            }
            guard inbound.channel.isMonitored || inbound.channel.kind == .direct else { return }
            let burst = inbound.header.messageID
            let wasReceiving = rx?.burst == burst
            pendingBurstInfo[burst] = start
            pendingRoutes[burst] = relayed ? .relay : PTTEngine.route(for: endpoint)
            apply(floor.remoteBurstStarted(channel: inbound.channel.id, burst: burst,
                                           sender: sender, timestamp: start.timestamp))
            floor.remoteActivity(channel: inbound.channel.id, burst: burst)
            // Receipt: tells the talker we're really playing (or holding) it, so it doesn't fall
            // back to push/relay. Only once reception started: a burst we drop (we're busy on
            // another channel) must get no receipt, so the talker leaves it in the relay.
            // (Once: BURST_START repeats every 500 ms.)
            if !wasReceiving, rx?.burst == burst, let endpoint, let contact = self.contact(sender) {
                sendHello(to: contact, endpoints: [endpoint], receipt: true)
            }
            // startReception has taken what it needs; nothing to keep for a dropped or repeated start.
            pendingBurstInfo[burst] = nil
            pendingRoutes[burst] = nil
        case .voice(let index, let frames):
            let burst = inbound.header.messageID
            if var r = rx, r.burst == burst, r.channel.id == inbound.channel.id {
                for (offset, frame) in frames.enumerated() { r.jitter.insert(index: index + UInt32(offset), frame: frame) }
                rx = r
                floor.remoteActivity(channel: r.channel.id, burst: burst)
            } else if !floor.isReceiving(burst: burst, on: inbound.channel.id) {
                earlyVoice.append((index, frames), for: burst)
            }
        case .burstEnd(let end):
            let burst = inbound.header.messageID
            // The whole message is here: its one-time key goes now. Nobody, us included, can
            // open a copy of it any more.
            if let keyID = oneTimeKeyForBurst.removeValue(forKey: burst) {
                prekeys.oneTime.consume(keyID)
                saveOneTimeKeys()
            }
            // Receipt for the whole message (the talker relays it if this never arrives): only
            // for a message we're playing or just played, never one we dropped.
            if rx?.burst == burst || recentlyPlayed.contains(burst), let endpoint, let contact = self.contact(sender) {
                sendHello(to: contact, endpoints: [endpoint], receipt: true)
            }
            guard var r = rx, r.burst == burst else { return }
            // The frame count is the sender's claim: cap it to the longest burst anyone can send,
            // and give the drain a deadline, so a bogus end can't pin us in "receiving".
            let longest = UInt32(PTTEngine.maxBurstDuration * 1000) / UInt32(max(1, r.frameMilliseconds)) + 50
            r.jitter.markEnded(frameCount: min(end.frameCount, longest))
            r.draining = true
            let buffered = Double(r.jitter.bufferedCount * r.frameMilliseconds) / 1000
            r.drainDeadline = Date().addingTimeInterval(buffered + 2.5)
            rx = r
            apply(floor.remoteBurstEnded(channel: r.channel.id, burst: burst), draining: true)
        case .callAlert(let alert):
            if let padText = alert.padText {
                // Sealed with the pair's one-time pad: opened by `PadBook` alone, shown as a pad
                // message alone. Never by the lines below, where it would look like a bare page.
                receivePadText(padText, alert: alert, inbound: inbound, relayed: relayed)
            } else if holds(sender) {
                emit(.message("Call alert from \(contact(sender)?.name ?? alert.name) · held by Do Not Disturb"))
            } else {
                // The name we know them by: the one in the alert is whatever the sender typed,
                // and in a group any member could put someone else's there.
                let name = contact(sender)?.name ?? alert.name
                audioOrNotify(.callAlert, title: "Call alert", body: "\(name) is trying to reach you")
                emit(.callAlert(from: name, text: alert.text))
            }
        case .wake(let wake):
            if let contact = self.contact(sender) { respondToWake(wake, from: contact) }
        case .groupInvite(let invite):
            acceptInvite(invite, from: sender)
        case .groupLeave(let leave):
            if let i = channelIndex[leave.groupID], state.channels[i].kind == .group, let contact = self.contact(sender),
               state.channels[i].members.contains(contact.id) {
                state.channels[i].members.removeAll { $0 == contact.id }
                // Remembered like a removal, so an invite from a member who missed the leave
                // doesn't put them back (PROTOCOL.md §5.2).
                let removal = GroupRemoval(member: contact.id, epoch: state.channels[i].keys.epoch &+ 1)
                state.channels[i].removed = Array(((state.channels[i].removed ?? []).filter { $0.member != contact.id }
                                                   + [removal]).suffix(GroupRemoval.maxKept))
                save()
                // They keep the old group key: the remaining member who sorts first replaces it.
                let remaining = state.channels[i].members + [identity.id]
                if remaining.min() == identity.id { rekeyGroup(at: i) }
            }
        case .card(let card):
            // Their full signed card, e.g. after pairing face to face: tokens, prekey, addresses.
            guard let i = contactsBySender[sender], state.contacts[i].id == card.id else { return }
            if state.contacts[i].apply(card: card) { save() }
        case .pqOffer(let offer):
            handleRekeyOffer(offer, from: sender)
        case .pqAccept(let accept):
            handleRekeyAccept(accept, from: sender)
        case .oneTimeKeys(let batch):
            guard let i = contactsBySender[sender] else { return }
            state.contacts[i].add(oneTimeKeys: batch.keys)
            save()
        }
    }

    /// Where to seal a message for a contact (PROTOCOL.md §6.2): only once our session with them
    /// is post-quantum, and only to one of their one-time keys (used up here) or their signed
    /// prekey — never their static key.
    private func sealTarget(forContactAt i: Int) -> SealTarget? {
        let contact = state.contacts[i]
        // A contact whose one-time pad is established gets nothing with content until the pad is
        // mixed into the session, exactly as nothing is sealed under epoch 0 (PADLINK.md §7.3
        // rule 2). Every burst and every sealed text comes through here.
        guard !padHolds(contact.id) else { return nil }
        guard let session = directChannel(for: contact.id)?.session, session.isQuantumSafe,
              let epoch = session.keys(forEpoch: session.sendEpoch), epoch.epoch >= 1 else { return nil }
        let oneTime = state.contacts[i].takeOneTimeKey()
        return SealTarget(identity: contact.identity, oneTimeKey: oneTime, prekey: contact.reachability.prekey,
                          epoch: epoch)
    }

    /// Which one-time key opened a burst still being received.
    private var oneTimeKeyForBurst: [MessageID: UInt32] = [:]

    /// The watch opened messages sealed to these one-time keys: delete them here too.
    func oneTimeKeysUsedOnWatch(_ ids: [UInt32]) {
        queue.async { [self] in
            guard !ids.isEmpty else { return }
            for id in ids { prekeys.oneTime.markUsed(id) }
            saveOneTimeKeys()
        }
    }

    /// One-time keys the notification extension opened messages with: mark them used, so they
    /// are deleted once the message's relay copy can no longer be fetched again.
    private func takeOneTimeKeysUsedElsewhere() {
        let used = RelayInbox.takeUsedOneTimeKeys()
        guard !used.isEmpty else { return }
        for id in used { prekeys.oneTime.markUsed(id) }
        saveOneTimeKeys()
    }

    private func saveOneTimeKeys() {
        OneTimeKeyKeychain.save(prekeys.oneTime)
        scheduleSyncs()
    }

    // MARK: - Post-quantum session ratchet (PROTOCOL.md §5.3)

    /// A quantum-safe epoch is replaced this often (rekeys start only while the app is open).
    static let rekeyInterval: TimeInterval = 24 * 3600
    /// A pending offer is re-sent this often while the contact is linked.
    static let offerResend: TimeInterval = 8
    private var lastOfferSent: [ChannelID: Date] = [:]
    private var offersRelayed: Set<String> = []

    /// Sends PQ_OFFER / PQ_ACCEPT fragments: on the live link, else to their last addresses and
    /// (once per message) through the relay.
    private func deliverRekey(_ packets: [Data], relayKey: String, to contact: Contact) {
        if isLinked(contact.senderID), let link = links[contact.senderID] {
            for packet in packets { send(packet, via: link.endpoint) }
            return
        }
        for packet in packets { sendToCandidates(packet, contact.reachability.candidates) }
        // Each fragment also as a silent push (once per offer or accept): the other phone
        // handles it in the background, so the exchange completes without either app open.
        let first = offersRelayed.insert(relayKey).inserted
        if first, let apns {
            for packet in packets {
                if let wire = shield(packet) { apns.sendBackground(wire, to: contact) }
            }
        }
        guard first, let relay, state.settings.relayEnabled,
              let mailbox = contact.reachability.relayMailbox,
              let payload = Relay.encode(packets: shieldAll(packets)) else { return }
        Task { [weak self] in
            if let name = try? await relay.upload(payload: payload, tag: Relay.tag(mailbox: mailbox)) {
                self?.queue.async {
                    self?.state.relayUploads[name] = Date().addingTimeInterval(Relay.lifetime)
                    self?.save()
                }
            }
        }
    }

    /// Starts (or re-sends) a rekey with a contact when it's due: right away while the session is
    /// still at the classical epoch 0, then daily, while the app is open.
    private func rekeyIfDue(_ contact: Contact, now: Date = Date()) {
        guard !state.watchPrimary, let i = channelIndex[directChannel(for: contact.id)?.id ?? .random()],
              var session = state.channels[i].session else { return }
        // We answered their offer but haven't heard from them under the new epoch yet, so we
        // can't use it. Ask them to confirm instead of waiting for them to talk first.
        if session.sendEpoch < session.epoch {
            askToConfirmEpoch(contact)
            return
        }
        // ML-KEM failed its self-test on this device: no exchange is started.
        guard kemWorks else { return }
        // A contact whose one-time pad is established, on a session the pad is not mixed into
        // (a first mix, or any start from epoch 0): the only offer this phone makes is one made
        // with a link cell of the pad (PADLINK.md §7.2, §7.3 rule 1). Never the code below.
        if isEstablished(contact.id), !session.isPadSeeded {
            padRekey(contact, at: i, now: now)
            return
        }
        let due = !session.isQuantumSafe || now.timeIntervalSince(session.epochStarted) > PTTEngine.rekeyInterval
        guard due || session.hasPendingOffer else { return }
        // From the background only on a live link: anything else wakes their phone by push.
        guard isForeground || isLinked(contact.senderID) else { return }
        // Re-send briskly while they're live; otherwise once a minute to their last addresses
        // (the relay gets each offer once).
        let every = isLinked(contact.senderID) ? PTTEngine.offerResend : 60
        guard now.timeIntervalSince(lastOfferSent[state.channels[i].id] ?? .distantPast) >= every else { return }
        guard var offer = try? session.offer(now: now),
              let keys = session.channelKeys(channelID: state.channels[i].id, epoch: offer.baseEpoch) else { return }
        // From the classical epoch: signed, so a peer already post-quantum can believe a restart.
        if offer.baseEpoch == 0 { try? offer.signRestart(by: identity, channelID: state.channels[i].id) }
        guard let packets = try? builder.sealFragmented(.pqOffer, plaintext: offer.encoded, keys: keys) else { return }
        state.channels[i].apply(session: session)
        lastOfferSent[state.channels[i].id] = now
        save()
        noteLink(contact.id, "offer \(offer.offerID.bytes.prefix(2).hex) sent, base epoch \(offer.baseEpoch)"
                 + (isLinked(contact.senderID) ? " (live)" : " (addresses, push, relay)"))
        deliverRekey(packets, relayKey: "offer-\(offer.offerID)", to: contact)
    }

    /// New offers answered per contact in the last minute. Each one costs an ML-KEM encapsulation
    /// and replaces session state, so only so many are answered (`maxOffersAnswered`); a re-send
    /// of the offer already answered costs nothing and isn't counted.
    private var offersAnswered: [IdentityID: [Date]] = [:]
    static let maxOffersAnswered = 6
    /// The offer whose answer is known to be on disk, per contact: its re-sends need no new write.
    private var acceptOnDisk: [IdentityID: MessageID] = [:]
    /// A contact's restart of our session is accepted at most this often, by our own clock.
    static let peerRestartInterval: TimeInterval = 600
    /// A restart of theirs that came sooner than that, per contact (the newest only): answered
    /// when the time is up, unless the session was started over some other way first.
    private var restartsWaiting: [IdentityID: PQOffer] = [:]

    private func handleRekeyOffer(_ offer: PQOffer, from sender: SenderID) {
        guard !state.watchPrimary, kemWorks, let contact = self.contact(sender),
              let i = channelIndex[directChannel(for: contact.id)?.id ?? .random()],
              var session = state.channels[i].session else { return }
        let channelID = state.channels[i].id
        if offer.baseEpoch > session.epoch {
            // They're past an epoch we never reached: our state was lost or diverged. Start over.
            restartSession(with: contact, reason: "their offer is from epoch \(offer.baseEpoch), we're at \(session.epoch)")
            return
        }
        let now = Date()
        let isRepeat = session.hasAnswered(offer.offerID)
        var answered = (offersAnswered[contact.id] ?? []).filter { now.timeIntervalSince($0) < 60 }
        if !isRepeat, answered.count >= PTTEngine.maxOffersAnswered {
            noteLinkQuietly(contact.id, kind: "offers", "not answering their offers for a moment: "
                            + "\(answered.count) answered in the last minute")
            return
        }
        // Padlink (PADLINK.md §7.1, Responder). The offer already answered was dealt with by
        // `isRepeat`: it gets its stored accept again further down, and nothing here looks at
        // it. For any other offer, in this order and before anything may replace the session:
        //   - pad fields are checked against the pad: the cell they name must be a fresh link
        //     cell of theirs above every one accepted before, and the tag must verify. If not,
        //     the offer is ignored, and nothing has changed (a forged reference burns no pad);
        //   - without pad fields, a contact whose pad is established is answered only where
        //     §7.3 rule 1 allows it (`padAllowsPlainOffer`).
        var padCell: PadLinkCell?
        if !isRepeat {
            if offer.padRef != nil || offer.padTag != nil {
                guard let cell = verifiedPadCell(of: offer, from: contact, channelID: channelID) else { return }
                padCell = cell
                // A pad tag of theirs verified: that establishes the pad on this phone (§7.3),
                // whatever becomes of the offer, and lets a first mix be tried again (§7.2).
                if !isEstablished(contact.id) || padRecord(contact.id)?.mixTried == true {
                    establish(contact.id)
                    updatePadRecord(contact.id) { $0.mixTried = false }
                    save()
                    guard let current = state.channels[i].session else { return }
                    session = current   // rule 3 may have dropped a pending offer of ours
                }
            } else if isEstablished(contact.id) {
                guard padAllowsPlainOffer(offer, session: session, from: contact, channelID: channelID, now: now) else { return }
            }
        }
        if offer.baseEpoch == 0, session.epoch > 0, !isRepeat {
            // An offer from the classical epoch while we're past it: only a genuine restart (they
            // lost or reset their side) may take us back, and only if they signed it. Epoch 0 is
            // keyed by the static X25519 keys alone, so without the signature anyone who stole or
            // broke one could replace our post-quantum session with one of their own.
            // (While we're at epoch 0 ourselves the signature isn't asked for: TestFlight builds
            // 17 to 20 sent their first offer unsigned, and would never link with this one.)
            guard offer.hasValidRestartSignature(from: contact.identity, channelID: channelID) else {
                noteLink(contact.id, "refused an unsigned offer from epoch 0 (we're at \(session.epoch))")
                return
            }
            guard Double(offer.timestamp) / 1000 > session.epochStarted.timeIntervalSince1970 + 30 else { return }
            // And not again and again: one restart of theirs per ten minutes of our clock (a
            // date in the future means the clock was set back since; that doesn't lock them out).
            // One that comes sooner waits here and is answered when the time is up. It can't be
            // left to their re-sends: an offer goes out by push and relay only once, so with our
            // app in the background nothing would bring it again.
            // (A restart whose pad tag verified is not held to this: the limit is there because a
            // signature is all that speaks for a restart without pad, while one with pad spends a
            // link cell of theirs that can never be used again, so it cannot be repeated.)
            if padCell == nil, let last = state.linkResets.first(where: { $0.id == contact.id })?.last {
                let since = now.timeIntervalSince(last)
                guard since < 0 || since > PTTEngine.peerRestartInterval else {
                    let minutes = Int(since / 60), every = Int(PTTEngine.peerRestartInterval / 60)
                    noteLinkQuietly(contact.id, kind: "restart", "their restart waits: the last one was "
                                    + "\(minutes) min ago (one is accepted every \(every) min)")
                    let isNew = restartsWaiting[contact.id]?.offerID != offer.offerID
                    restartsWaiting[contact.id] = offer
                    if isNew {
                        let id = contact.id, offerID = offer.offerID
                        queue.asyncAfter(deadline: .now() + (PTTEngine.peerRestartInterval - since + 1)) { [weak self] in
                            // Still the one waiting: not answered since, and no newer one came.
                            guard let self, let waiting = self.restartsWaiting[id], waiting.offerID == offerID else { return }
                            self.restartsWaiting[id] = nil
                            self.handleRekeyOffer(waiting, from: sender)
                        }
                    }
                    return
                }
            }
            restartSession(with: contact, reason: "they restarted from epoch 0", offerNow: false)
            guard let fresh = state.channels[i].session, fresh.epoch == 0 else { return }
            session = fresh
            notePeerReset(by: contact.id, at: now)
            emit(.message("\(contact.name) reset your secure link"))
        }
        let before = state.channels[i]
        let result = try? session.receive(offer: offer, channelID: channelID, localID: identity.id, peerID: contact.id,
                                          padCell: padCell, established: isEstablished(contact.id))
        noteLink(contact.id, "offer \(offer.offerID.bytes.prefix(2).hex) received (base \(offer.baseEpoch), we're at "
                 + "\(state.channels[i].session?.epoch ?? 0)): " + (result.map { r -> String in
                     if case .reply = r { return "answering" } else { return "ignored" } } ?? "failed"))
        // Counted unless it cost nothing (an ignored offer is turned down before any key is made).
        if !isRepeat, result != PairSession.OfferResult.ignore {
            answered.append(now)
            offersAnswered[contact.id] = answered
        }
        guard let result, case .reply(let accept) = result,
              let keys = session.channelKeys(channelID: channelID, epoch: offer.baseEpoch),
              let packets = try? builder.sealFragmented(.pqAccept, plaintext: accept, keys: keys) else { return }
        // Never send an accept that isn't on disk. If the app died between the two, we'd come
        // back without the epoch they now use, and nothing either side sends would open. An
        // answer that can't be saved doesn't exist: they offer again, and that one may succeed.
        if !isRepeat || acceptOnDisk[contact.id] != offer.offerID {
            state.channels[i].apply(session: session)
            guard saveNow() else {
                state.channels[i] = before
                noteLink(contact.id, "couldn't save the new keys: not answering (their offer comes again)")
                return
            }
            acceptOnDisk[contact.id] = offer.offerID
        }
        // Padlink, the order of writes (PADLINK.md §6.3): the session is on disk; now the link
        // cell this answer consumed is zeroed in the pad file (and a cell reserved for an offer
        // of ours that this answer replaced); only then is the accept sent. If the pad file
        // cannot be written, nothing is sent: their offer comes again, and the same stored
        // accept goes out once the write has worked. (No pad involved: nothing to do, true.)
        guard reconcilePad(contact.id) else {
            noteLink(contact.id, "couldn't save the one-time pad: not answering yet (their offer comes again)")
            return
        }
        deliverRekey(packets, relayKey: "accept-\(offer.offerID)", to: contact)
        log.info("Rekeyed a session (responder) to epoch \(session.epoch)")
    }

    private func handleRekeyAccept(_ accept: PQAccept, from sender: SenderID) {
        guard !state.watchPrimary, kemWorks, let contact = self.contact(sender),
              let i = channelIndex[directChannel(for: contact.id)?.id ?? .random()],
              var session = state.channels[i].session else { return }
        let wasClassical = session.epoch == 0
        // Padlink (PADLINK.md §7.1, Initiator, on the accept): an offer made with a link cell is
        // completed only by an accept whose tag verifies under that cell, which the session
        // checks before anything else touches the accept. The cell is still in the pad file,
        // reserved for this offer. (No pad offer pending: nil and false, which is protocol 2.)
        let wasPadOffer = session.hasPendingPadOffer, wasPadHeld = padHolds(contact.id)
        let padCell = wasPadOffer ? session.pendingOfferID.flatMap { vault.book(for: contact.id)?.reservedLinkCell(for: $0) } : nil
        let done = (try? session.receive(accept: accept, channelID: state.channels[i].id, localID: identity.id,
                                         peerID: contact.id, padCell: padCell,
                                         established: isEstablished(contact.id))) == true
        noteLink(contact.id, "accept for offer \(accept.offerID.bytes.prefix(2).hex) received: "
                 + (done ? "now at epoch \(session.epoch)" : "doesn't match our pending offer (\(session.hasPendingOffer ? "have one" : "none"))"))
        guard done else { return }
        // On disk before anything goes out under the new epoch, for the same reason as an accept.
        // If it can't be saved we stay where we were, pending offer included: it is re-sent, and
        // their answer to it (the same one) completes the exchange then.
        let before = state.channels[i]
        state.channels[i].apply(session: session)
        guard saveNow() else {
            state.channels[i] = before
            noteLink(contact.id, "couldn't save the new keys: keeping our offer (their answer comes again)")
            return
        }
        lastOfferSent[state.channels[i].id] = nil
        if wasPadOffer {
            padOfferOnDisk[contact.id] = nil
            // Their tag on the accept verified, which establishes the pad as well (§7.3).
            establish(contact.id)
            updatePadRecord(contact.id) { record in
                record.mixTried = false
                record.firstMixAfter = nil
            }
            save()
            // The order of writes (§6.3): the session is on disk; now the link cell is zeroed in
            // the pad file, so the mask that went into the new root exists nowhere any more.
            // Until that write has worked nothing with content goes out (`padHolds`), and nothing
            // else is sealed under the new keys either (`padKeysHeldBack`), so the new epoch is
            // not confirmed to them; housekeeping tries again and then does both.
            guard reconcilePad(contact.id) else {
                noteLink(contact.id, "couldn't save the one-time pad: holding the new keys back until it is saved")
                return
            }
        }
        log.info("Rekeyed a session (initiator) to epoch \(session.epoch)")
        // Sealed under the new epoch: confirms it to them (by every path, relay included: until
        // it arrives they can't send to us), and carries fresh one-time keys.
        confirmEpoch(to: contact, force: true)
        topUpOneTimeKeys(for: contact, theyHold: nil)
        // The first post-quantum epoch after a start or restart: the group invites that waited
        // for it go out now. A later rekey changes nothing for them. (Nor does one that only now
        // made the link pad-seeded: what waited for the pad goes out too.)
        if wasClassical || (wasPadHeld && !padHolds(contact.id)) { sessionSecured(with: contact) }
        publish()
    }

    // MARK: - One-time pad: in the link (docs/PADLINK.md §6.3, §7)
    //
    // Fail closed. For a contact whose pad is established, the link starts and restarts only
    // through the pad, and carries nothing until the pad is mixed into its keys. Where a write
    // that has to come first fails, nothing is sent; where the pad is used up, lost or
    // unreadable, the link waits. There is no path back to an exchange without the pad short
    // of removing the pad by hand.

    /// How long the phone whose identity sorts higher waits before it starts the first mix
    /// itself (§7.2): the lower one starts at once, and two offers at once would cost a cell.
    static let padFirstMixWait: TimeInterval = 60
    /// §7.3 rule 5: this phone restarts an established link by itself at most this often.
    static let padAutoRestartInterval: TimeInterval = 24 * 3600

    /// Contacts whose pad file is behind their session: a write §6.3 asks for has failed.
    /// Nothing with content goes to them until it has worked; housekeeping tries again.
    private var padUntidy: Set<IdentityID> = []
    /// The pending pad offer that is known to be on disk with its session, per contact. An
    /// offer is sent only once it is: a relaunch that had forgotten it could not complete the
    /// answer, and the link cell it took would be wasted on both phones.
    private var padOfferOnDisk: [IdentityID: MessageID] = [:]
    /// The last restart without pad that was refused, per contact: its re-sends count once.
    private var lastRefusedRestart: [IdentityID: MessageID] = [:]

    /// §7.3 rule 2: this contact's pad is established and the pad is not (yet, or no longer
    /// provably) what the session's keys rest on. Then nothing with content goes to them, as
    /// under epoch 0: no voice, call alert, text, one-time keys or group key. False for every
    /// contact without an established pad.
    private func padHolds(_ id: IdentityID) -> Bool {
        guard isEstablished(id) else { return false }
        if padUntidy.contains(id) { return true }
        return !(directChannel(for: id)?.session?.isPadSeeded ?? false)
    }

    /// The keys this session seals with came out of a pad-mixed exchange whose link cell is
    /// not zeroed on disk yet (`handleRekeyAccept`, when the pad file would not take the
    /// write). §6.3: the session, then the pad file, then anything is sent. So until
    /// housekeeping has made that write, nothing at all is sealed under those keys: no HELLO
    /// either, which would confirm the new epoch to them as surely as voice would. False for
    /// every contact without a pad.
    private func padKeysHeldBack(_ id: IdentityID) -> Bool {
        guard padUntidy.contains(id), let session = directChannel(for: id)?.session,
              let mixed = session.padEpoch else { return false }
        return session.epoch == mixed && session.sendEpoch == mixed
    }

    private func directIndex(for id: IdentityID) -> Int? {
        state.channels.firstIndex { $0.kind == .direct && $0.members == [id] }
    }

    /// The contact's pad becomes established on this phone (§7.3): it holds four link cells it
    /// can still take, or a pad tag of theirs verified. Does nothing if it already is. The
    /// caller saves.
    ///
    /// Rule 3: a pending offer of ours without pad is discarded with it. The rule names the one
    /// from epoch 0; here it is any such offer from an epoch that is not pad-seeded, because
    /// rule 1 no longer lets this phone send or complete any of them.
    private func establish(_ id: IdentityID) {
        guard !isEstablished(id) else { return }
        updatePadRecord(id) { $0.established = true }
        if let i = directIndex(for: id), var session = state.channels[i].session,
           session.hasPendingOffer, !session.hasPendingPadOffer, !session.isPadSeeded {
            session.dropPendingOffer()
            state.channels[i].apply(session: session)
            lastOfferSent[state.channels[i].id] = nil
        }
        noteLink(id, "one-time pad established: from now on this link starts and restarts only with the pad")
    }

    /// §7.3 names a condition, not a moment: a contact's pad is established once this phone
    /// holds four link cells it can still take. `padExchangeEnded` sees to that when the
    /// pairing screen says the exchange is over. If the app was closed before the screen could
    /// say so (swiped away with the phones still together, or killed), the pad file holds the
    /// cells and nothing has flagged the contact: the link would stay off the pad, and
    /// nobody would be told. So it is caught up at launch. Does nothing for a contact that is
    /// established already, or whose pad is absent, unreadable or too small.
    private func establishIfReady(_ contact: Contact) {
        let id = contact.id
        guard !isEstablished(id), vault.book(for: id)?.canEstablish == true else { return }
        establish(id)
        // On disk before the first pad offer can go out, as in `padExchangeEnded`.
        _ = saveNow()
        startFirstMix(with: contact)
    }

    /// Brings the contact's pad file in step with its session (PADLINK.md §6.3). Run at
    /// launch, after every change of the session, and before anything is sent that the pad
    /// file has to be ahead of:
    ///
    ///   - the link cell of theirs named by the session's stored accept is spent if it is not;
    ///   - a link cell of ours still reserved for an offer the session no longer holds is
    ///     spent (its offer key has tagged a message, or may have);
    ///   - a pending pad offer whose reserved cell the pad can no longer produce is dropped.
    ///
    /// It always works from the session in `state`, so it runs only once a new session has
    /// been put there, and never between reserving a cell and making its offer.
    ///
    /// False when the pad file had to be written and could not be (or cannot be read in this
    /// run while the session's last answer was to a pad offer): the caller then sends nothing
    /// that the write had to precede. True when there is nothing to do, as for every contact
    /// without a pad.
    @discardableResult
    private func reconcilePad(_ id: IdentityID) -> Bool {
        guard let i = directIndex(for: id), var session = state.channels[i].session else { return true }
        guard var book = vault.book(for: id) else {
            padUntidy.remove(id)
            // Unreadable in this run: nothing is decided, and nothing is sent on its account.
            if vault.isUnavailable(id) { return session.answeredPadRef == nil }
            // No pad at all (never made, removed, or lost): a pending pad offer's cell is gone.
            if session.hasPendingPadOffer { dropPadOffer(of: &session, at: i, for: id, why: "its link cell is gone") }
            return true
        }
        let before = book
        // (Not for an answer the session already held when this pad was made: that reference
        // names a cell of an earlier pad, see `PadRecord.answeredBefore`.)
        if let ref = session.answeredPadRef, session.answeredOfferID != padRecord(id)?.answeredBefore {
            book.spendPeerLinkCell(ref)
        }
        if let held = book.reservation, held.offerID != session.pendingOfferID {
            book.spendReserved(offerID: held.offerID)
        }
        if book != before {
            guard vault.commit(book, for: id) else {
                padUntidy.insert(id)
                return false
            }
        }
        padUntidy.remove(id)
        if session.hasPendingPadOffer, session.pendingOfferID.flatMap({ book.reservedLinkCell(for: $0) }) == nil {
            dropPadOffer(of: &session, at: i, for: id, why: "its link cell is gone")
        }
        return true
    }

    private func dropPadOffer(of session: inout PairSession, at i: Int, for id: IdentityID, why: String) {
        session.dropPendingOffer()
        state.channels[i].apply(session: session)
        padOfferOnDisk[id] = nil
        save()
        noteLink(id, "dropped our pending pad offer: \(why)")
    }

    /// Housekeeping: every pad in step with its session again (an offer may just have
    /// expired), and for a contact where an earlier pad write had failed and now worked, what
    /// `handleRekeyAccept` held back until the link cell was zeroed on disk.
    private func tidyPads() {
        for id in Set(vault.contacts).union(padUntidy) {
            let wasUntidy = padUntidy.contains(id)
            guard reconcilePad(id), wasUntidy, let contact = contact(id: id) else { continue }
            noteLink(id, "the one-time pad is saved")
            if let session = directChannel(for: id)?.session, session.sendEpoch == session.epoch, session.epoch >= 1 {
                confirmEpoch(to: contact, force: true)
                topUpOneTimeKeys(for: contact, theyHold: nil)
                sessionSecured(with: contact)
            }
        }
    }

    /// §7.2, first mix: the pad is established, a link cell is there and the session is not
    /// pad-seeded. The phone whose identity sorts lower offers at once. The higher one only
    /// if the link is still not pad-seeded a minute from now: the time is kept with the
    /// contact (`rekeyIfDue` goes by it, also after a suspension or a relaunch), and a timer
    /// brings the offer when it is up and the app is still running.
    private func startFirstMix(with contact: Contact) {
        let id = contact.id
        guard let i = directIndex(for: id), let session = state.channels[i].session,
              !session.isPadSeeded, !session.hasPendingPadOffer,
              (vault.book(for: id)?.counts.freshLinkCells ?? 0) > 0 else {
            publish()
            return
        }
        if PadBook.isLow(local: identity.id, peer: id) {
            updatePadRecord(id) { $0.firstMixAfter = nil }
            lastOfferSent[state.channels[i].id] = nil
            save()
            rekeyIfDue(contact)
        } else {
            updatePadRecord(id) { $0.firstMixAfter = Date().addingTimeInterval(PTTEngine.padFirstMixWait) }
            save()
            queue.asyncAfter(deadline: .now() + PTTEngine.padFirstMixWait + 0.5) { [weak self] in
                guard let self, let contact = self.contact(id: id) else { return }
                self.rekeyIfDue(contact)
            }
        }
    }

    /// `rekeyIfDue` for a contact whose pad is established and whose session is not
    /// pad-seeded (and is confirmed: `sendEpoch == epoch`). Sends a pad offer or nothing.
    ///
    /// A new offer, in this order (PADLINK.md §6.2, §6.3): an offer ID is chosen and a link
    /// cell reserved for it; the pad file is written (if that fails there is no offer); the
    /// session makes the offer and its tag with the cell; the session is written; only then
    /// is the offer sent. A re-send touches no pad. With no link cell left, or no readable
    /// pad, nothing is sent: the link waits for a pairing, for the other phone's offer, or
    /// for the pad to be removed.
    private func padRekey(_ contact: Contact, at i: Int, now: Date) {
        let id = contact.id, channelID = state.channels[i].id
        // From the background only on a live link, as for any rekey.
        guard isForeground || isLinked(contact.senderID) else { return }
        // In step first: a cell left reserved by an offer the session lost is spent here, not
        // handed to a second offer (one key, one message).
        guard reconcilePad(id), var session = state.channels[i].session else { return }
        // Rule 3, for state that still holds such an offer (`establish` drops it otherwise).
        if session.hasPendingOffer, !session.hasPendingPadOffer {
            session.dropPendingOffer()
            state.channels[i].apply(session: session)
            lastOfferSent[channelID] = nil
            save()
        }
        let resend = session.hasPendingPadOffer && session.pendingOfferBaseEpoch == session.epoch
        if !resend, session.hasPendingPadOffer {
            // A pad offer left over from another epoch (the session clears its offer whenever
            // the epoch moves, so only damaged state holds one): it can never complete. Dropped,
            // and its link cell spent, before another cell is asked for.
            dropPadOffer(of: &session, at: i, for: id, why: "it was made from another epoch")
            guard reconcilePad(id) else { return }
        }
        if !resend {
            let record = padRecord(id)
            // The higher phone's minute (first mix).
            if let after = record?.firstMixAfter, now < after { return }
            // §7.2: a pad offer from an epoch past 0 is not made again by itself.
            if session.epoch >= 1, record?.mixTried == true { return }
        }
        let every = isLinked(contact.senderID) ? PTTEngine.offerResend : 60
        guard now.timeIntervalSince(lastOfferSent[channelID] ?? .distantPast) >= every else { return }

        var offer: PQOffer
        if resend {
            guard let pending = try? session.offer(now: now) else { return }
            offer = pending
        } else {
            guard var book = vault.book(for: id) else {
                noteLinkQuietly(id, kind: "pad", vault.isUnavailable(id)
                                ? "the one-time pad can't be read right now: no key exchange is started"
                                : "the one-time pad is no longer on this phone: the link can't be secured (pair again in person, or remove the pad)")
                return
            }
            let offerID = MessageID.random()
            guard let cell = book.reserveLinkCell(for: offerID) else {
                noteLinkQuietly(id, kind: "pad", "pad used up: no link cell left to secure the link with (pair again in person)")
                return
            }
            // PAD FILE: the reservation, before the cell's offer key tags anything.
            guard vault.commit(book, for: id) else {
                noteLinkQuietly(id, kind: "padwrite", "couldn't save the one-time pad: no offer made")
                return
            }
            guard let made = try? session.padOffer(offerID: offerID, cell: cell, channelID: channelID, localID: identity.id,
                                                   peerID: id, now: now), made.offerID == offerID else {
                reconcilePad(id)   // the reservation has no offer: its cell is spent, never offered again
                return
            }
            offer = made
            state.channels[i].apply(session: session)
            updatePadRecord(id) { record in
                record.firstMixAfter = nil
                if made.baseEpoch >= 1 { record.mixTried = true }
            }
        }
        // Whatever happened above, the only offer that leaves this function is one made with a
        // link cell: this contact's pad is established and the session is not pad-seeded.
        guard offer.padFields != nil else { return }
        // From the classical epoch: signed as well, as every restart is. The pad fields are not
        // under the signature; their own tag binds them.
        if offer.baseEpoch == 0 { try? offer.signRestart(by: identity, channelID: channelID) }
        guard let keys = session.channelKeys(channelID: channelID, epoch: offer.baseEpoch),
              let packets = try? builder.sealFragmented(.pqOffer, plaintext: offer.encoded, keys: keys) else { return }
        lastOfferSent[channelID] = now
        // SESSION FILE: the pending offer, before it is sent.
        if padOfferOnDisk[id] != offer.offerID {
            guard saveNow() else {
                noteLink(id, "couldn't save the pending pad offer: not sent yet")
                return
            }
            padOfferOnDisk[id] = offer.offerID
        }
        noteLink(id, "pad offer \(offer.offerID.bytes.prefix(2).hex) sent, base epoch \(offer.baseEpoch), link cell "
                 + "\(offer.padRef?.description ?? "?")" + (isLinked(contact.senderID) ? " (live)" : " (addresses, push, relay)"))
        deliverRekey(packets, relayKey: "offer-\(offer.offerID)", to: contact)
    }

    /// PADLINK.md §7.1, Responder, step 2: the link cell of theirs that an offer with pad
    /// fields names, if the offer's tag verifies under it. Nil, and nothing has changed, in
    /// every other case: half a pair of fields, no pad here, a block this phone does not
    /// hold, a cell already spent or not above the highest one accepted from them, a wrong tag.
    private func verifiedPadCell(of offer: PQOffer, from contact: Contact, channelID: ChannelID) -> PadLinkCell? {
        let id = contact.id
        guard let pad = offer.padFields else {
            noteLinkQuietly(id, kind: "padoffer", "ignored their offer: half a pad reference")
            return nil
        }
        guard let book = vault.book(for: id) else {
            // They sent pad fields and this phone holds no pad for them: their phone still has
            // one (§9). Said on the contact page; the offer cannot be answered.
            if !vault.isUnavailable(id), padRecord(id)?.peerHoldsPad != true {
                updatePadRecord(id) { $0.peerHoldsPad = true }
                save()
            }
            noteLinkQuietly(id, kind: "padoffer", "ignored their offer: it was made with a one-time pad this phone "
                            + (vault.isUnavailable(id) ? "can't read right now" : "doesn't hold"))
            return nil
        }
        guard let cell = book.peerLinkCell(pad.ref),
              PairSession.padOfferVerifies(offer, cell: cell, channelID: channelID, localID: identity.id, peerID: id) else {
            noteLinkQuietly(id, kind: "padoffer", "ignored their offer: link cell \(pad.ref) is not usable here, or its tag doesn't verify")
            return nil
        }
        return cell
    }

    /// PADLINK.md §7.3 rule 1, for a new offer WITHOUT pad fields from a contact whose pad is
    /// established: whether it may go on to the session at all.
    ///
    ///   - From the session's own epoch, if the session is pad-seeded there: an ordinary rekey
    ///     of a link that already rests on the pad. Yes.
    ///   - From the epoch before an answer of ours that they have not confirmed (protocol 2's
    ///     step-back, epoch 1 or later): the session decides. It never undoes a pad-mixed
    ///     epoch for an offer without pad, and answers only if the epoch it steps back to is
    ///     pad-seeded.
    ///   - Anything else, epoch 0 always: no. In particular this is where a restart without
    ///     the pad stops, before it can replace the session. Such a restart (signed, while we
    ///     are past epoch 0) is counted, with its date, for the contact page: it is what their
    ///     phone sends once it has lost its pad.
    private func padAllowsPlainOffer(_ offer: PQOffer, session: PairSession, from contact: Contact,
                                     channelID: ChannelID, now: Date) -> Bool {
        if offer.baseEpoch == session.epoch, session.isPadSeeded { return true }
        if offer.baseEpoch >= 1, offer.baseEpoch &+ 1 == session.epoch, session.sendEpoch < session.epoch { return true }
        let id = contact.id
        if offer.baseEpoch == 0, session.epoch > 0, lastRefusedRestart[id] != offer.offerID,
           offer.hasValidRestartSignature(from: contact.identity, channelID: channelID) {
            lastRefusedRestart[id] = offer.offerID
            updatePadRecord(id) { record in
                record.refusedRestarts += 1
                record.refusedAt = now
            }
            save()
            noteLink(id, "refused their restart: it came without the one-time pad (\(padRecord(id)?.refusedRestarts ?? 1) so far)")
        } else {
            noteLinkQuietly(id, kind: "padless", "ignored their offer from epoch \(offer.baseEpoch) (we're at "
                            + "\(session.epoch)): without the one-time pad this link takes only a rekey of a pad-seeded epoch")
        }
        return false
    }

    /// PADLINK.md §7.3 rules 4 to 6: whether this phone may start its session with an
    /// established contact over and send a restart. Asked before the session is replaced.
    ///
    ///   - Rule 4: not while it holds an unconfirmed answer to a pad offer of theirs (a reset
    ///     by hand sends that answer again), and not when all it would replace is its own
    ///     pending pad offer from epoch 0 (which is kept, and sent again).
    ///   - Rule 6: not without a link cell it can still take. "Pad used up."
    ///   - Rule 5: by itself at most once in 24 hours, and never with the last link cell,
    ///     which is left for a reset by hand.
    private func padAllowsRestart(of contact: Contact, at i: Int, byUser: Bool) -> Bool {
        let id = contact.id
        if let session = state.channels[i].session {
            if session.answeredPadRef != nil, session.sendEpoch < session.epoch {
                noteLink(id, "not starting over: our answer to their pad offer is not confirmed yet"
                         + (byUser ? " (sent again)" : ""))
                if byUser {
                    resendAccept(to: contact, at: i)
                    emit(.message("Still securing the link with \(contact.name). The answer to their phone was sent again."))
                }
                return false
            }
            if session.epoch == 0, session.hasPendingPadOffer {
                noteLink(id, "not starting over: a restart with the one-time pad is already waiting for their answer"
                         + (byUser ? " (sent again)" : ""))
                if byUser {
                    lastOfferSent[state.channels[i].id] = nil
                    rekeyIfDue(contact)
                    emit(.message("Already restarting the link with \(contact.name). Waiting for their phone to answer."))
                }
                return false
            }
        }
        let book = vault.book(for: id)
        let cells = book?.counts.freshLinkCells ?? 0
        guard cells > 0 else {
            noteLink(id, "not starting over: " + (book == nil ? "the one-time pad is not on this phone" : "pad used up, no link cell left"))
            if byUser {
                emit(.message(book == nil
                    ? "The one-time pad for this link is no longer on this phone, so it can't restart the link. Pair again in person, or remove the pad."
                    : "Pad used up: this phone can't restart the link. Pair again in person to refill it."))
            }
            return false
        }
        if !byUser {
            guard cells > 1 else {
                noteLinkQuietly(id, kind: "padrestart", "not starting over by itself: the last link cell is kept for a reset by hand")
                return false
            }
            if let last = padRecord(id)?.lastAutoRestart {
                // (A date in the future means the clock was set back since: that doesn't lock it.)
                let since = Date().timeIntervalSince(last)
                guard since < 0 || since > PTTEngine.padAutoRestartInterval else {
                    noteLinkQuietly(id, kind: "padrestart", "not starting over by itself: it did so less than a day ago")
                    return false
                }
            }
        }
        return true
    }

    /// Sends the stored answer to the offer this session last answered once more, by every
    /// path. The session gives its stored accept only in reply to the offer it answers, and
    /// for that offer looks at nothing but the ID (`PairSession.receive(offer:)`, step 1): so
    /// it is asked with an offer that carries the ID and nothing else of the original.
    /// Nothing changes in the session, and the accept (its pad tag included) is the same one.
    private func resendAccept(to contact: Contact, at i: Int) {
        guard var session = state.channels[i].session, let offerID = session.answeredOfferID, session.epoch >= 1 else { return }
        let channelID = state.channels[i].id
        let again = PQOffer(offerID: offerID, baseEpoch: session.epoch - 1, timestamp: currentTimestamp(),
                            kemPublicKey: Data(count: PQKEM.publicKeyLength), dhPublicKey: Data(count: 32))
        guard let result = try? session.receive(offer: again, channelID: channelID, localID: identity.id, peerID: contact.id),
              case .reply(let accept) = result, session == state.channels[i].session,
              let stored = try? PQAccept(decoding: accept), stored.offerID == offerID,
              let keys = session.channelKeys(channelID: channelID, epoch: stored.baseEpoch),
              let packets = try? builder.sealFragmented(.pqAccept, plaintext: accept, keys: keys) else { return }
        // The same order as for a first send: the answer on disk, then the pad file, then the wire.
        if acceptOnDisk[contact.id] != offerID {
            guard saveNow() else { return }
            acceptOnDisk[contact.id] = offerID
        }
        guard reconcilePad(contact.id) else { return }
        deliverRekey(packets, relayKey: "accept-\(offerID)-\(currentTimestamp())", to: contact)
    }

    // MARK: - Starting a session over

    private var unknownEpochDrops: [IdentityID: [Date]] = [:]
    private var lastRestart: [IdentityID: Date] = [:]

    /// Throws away our session with a contact and starts again from epoch 0 (the static keys),
    /// then (unless we're answering their restart) offers a new post-quantum exchange. Used when
    /// the two sides have diverged, or from the contact page. At most once a minute.
    private func restartSession(with contact: Contact, reason: String, offerNow: Bool = true, force: Bool = false) {
        // Without a working ML-KEM there is no new session to start: keep the one we have.
        guard !state.watchPrimary, kemWorks,
              let i = channelIndex[directChannel(for: contact.id)?.id ?? .random()] else { return }
        // Already started over and waiting for their answer: give our offer time to reach them
        // (a new one would make the answer to the old one useless).
        if !force, offerNow, let current = state.channels[i].session, current.epoch == 0, current.hasPendingOffer { return }
        // A contact whose one-time pad is established: a restart of ours costs a link cell and
        // is refused here, BEFORE the session is replaced, whenever §7.3 rules 4 to 6 say so. A
        // phone that may not send a restart keeps the session it has. (`offerNow` false is us
        // answering their restart, which their pad tag has already paid for.)
        let padPaid = offerNow && isEstablished(contact.id)
        if padPaid, !padAllowsRestart(of: contact, at: i, byUser: force) { return }
        guard force || !offerNow || Date().timeIntervalSince(lastRestart[contact.id] ?? .distantPast) > 60,
              let fresh = try? Channel.direct(local: identity, peer: contact.identity, name: state.channels[i].name).session
        else { return }
        if padPaid {
            updatePadRecord(contact.id) { record in
                if !force { record.lastAutoRestart = Date() }
                record.firstMixAfter = nil   // a restart is offered at once, by whichever phone restarts
            }
        }
        padOfferOnDisk[contact.id] = nil
        lastRestart[contact.id] = Date()
        state.channels[i].apply(session: fresh)
        lastOfferSent[state.channels[i].id] = nil
        lagging[contact.id] = nil
        acceptOnDisk[contact.id] = nil
        restartsWaiting[contact.id] = nil
        // One-time keys they handed the old session may be gone on their side (or never theirs):
        // fresh ones come after the new exchange.
        if let c = contactsBySender[contact.senderID] { state.contacts[c].dropOneTimeKeys() }
        save()
        // The session that went may have held a pending pad offer: its link cell is spent now
        // (PADLINK.md §6.3, "after any change of session").
        reconcilePad(contact.id)
        noteLink(contact.id, "starting over: \(reason)")
        if offerNow { rekeyIfDue(contact) }
    }

    /// Contact page › Reset secure link.
    func resetLink(with id: IdentityID) {
        queue.async { [self] in
            guard let contact = contact(id: id) else { return }
            guard kemWorks else {
                emit(.message(PTTEngine.selfTestFailed))
                return
            }
            restartSession(with: contact, reason: "reset by you", force: true)
        }
    }

    /// The contact started our session over from their side: counted and dated (and saved), for
    /// the contact page and for the limit on how soon the next one is accepted.
    private func notePeerReset(by id: IdentityID, at date: Date) {
        if let r = state.linkResets.firstIndex(where: { $0.id == id }) {
            state.linkResets[r].count += 1
            state.linkResets[r].last = date
        } else {
            state.linkResets.append(LinkResets(id: id, count: 1, last: date))
        }
        save()
    }

    // MARK: - Stuck-peer repair

    /// A contact whose phone keeps sending under an older post-quantum epoch than the one we
    /// seal with, although it is there to be told. Kept in memory only.
    private struct Lagging {
        /// The epoch we send under, which they don't seem to hold.
        let sendEpoch: UInt16
        let since: Date
        /// Confirmations of that epoch sent since, each straight back to where their phone had
        /// just been heard, and when the last one needed (`splitConfirmations`) went out.
        var confirmations = 0
        var confirmedEnough: Date?
    }
    private var lagging: [IdentityID: Lagging] = [:]
    /// How long they have to stay behind, and how many confirmations they have to miss.
    static let splitAfter: TimeInterval = 120
    static let splitConfirmations = 3

    /// Called for every packet on our private channel with a contact, once it has been counted
    /// (`peerUsed`, `peerHeard`) and its path noted. `onLink`: it came on the live link.
    ///
    /// Sealed under an older epoch than ours: our confirmation (or our accept) hasn't reached
    /// them, and until it does they can't open what we send. Confirm again.
    ///
    /// Normally that is the end of it. A peer that stays behind all the same can't open the
    /// confirmation: the two sides have split (it answered our offer and lost the new epoch
    /// before saving it, or the exchange ended on different keys), and nothing in the protocol
    /// repairs that except starting over. That is done once this packet shows their phone, just
    /// now, still under the older epoch, more than `splitAfter` after we first saw it there and
    /// at least 30 s after the last of `splitConfirmations` confirmations. Each condition rules
    /// out an innocent case:
    ///   - a peer that is offline sends nothing, so nothing counts against it;
    ///   - a relayed packet can be hours old and one that came by silent push two minutes old:
    ///     neither shows where they are now, so only a packet on the live path counts;
    ///   - a confirmation counts only when it went straight back on that path (to old addresses
    ///     or by silent push it may simply be lost);
    ///   - a watch away from its iPhone works from a copy of the session that never advances,
    ///     and is behind in good health: only what the phone app alone sends counts, a HELLO
    ///     that reports one-time keys or a rekey offer;
    ///   - an away HELLO says their app is about to stop listening: what is sent back to it
    ///     can't be expected to arrive;
    ///   - epoch 0 never gets here (`handleInbound`): it is keyed by the static keys alone, and
    ///     a peer that is back there says so with a signed offer.
    private func confirmOrRepair(_ contact: Contact, session: PairSession, inbound: InboundPacket,
                                 onLink: Bool, relayed: Bool) {
        let epoch = inbound.header.epoch
        // Heard under the epoch we send with, or a rekey since: any count was about another epoch.
        if let known = lagging[contact.id], !session.peerIsBehind || known.sendEpoch != session.sendEpoch {
            lagging[contact.id] = nil
        }
        guard epoch < session.sendEpoch else { return }
        var fromTheirPhone = false
        if session.peerIsBehind, onLink, !relayed, epoch >= 1 {
            switch inbound.message {
            case .hello(let hello): fromTheirPhone = hello.heldOneTimeKeys != nil && !hello.isAway
            case .pqOffer: fromTheirPhone = true
            default: break
            }
        }
        let now = Date()
        if fromTheirPhone {
            if let lag = lagging[contact.id] {
                if now.timeIntervalSince(lag.since) > PTTEngine.splitAfter, let enough = lag.confirmedEnough,
                   now.timeIntervalSince(enough) >= 30 {
                    lagging[contact.id] = nil
                    restartSession(with: contact, reason: "they're still on epoch \(epoch) after "
                                   + "\(PTTEngine.splitConfirmations) confirmations")
                    return
                }
            } else {
                lagging[contact.id] = Lagging(sendEpoch: session.sendEpoch, since: now)
            }
        }
        let live = confirmEpoch(to: contact)
        if live, fromTheirPhone, var lag = lagging[contact.id] {
            lag.confirmations += 1
            if lag.confirmations == PTTEngine.splitConfirmations { lag.confirmedEnough = now }
            lagging[contact.id] = lag
        }
    }

    // MARK: - Link log (contact page › Link details)

    private var linkLog: [IdentityID: [String]] = [:]

    private func noteLink(_ id: IdentityID?, _ text: String) {
        guard let id else { return }
        let time = Date().formatted(date: .omitted, time: .standard)
        linkLog[id, default: []].append("\(time)  \(text)")
        if linkLog[id]!.count > 40 { linkLog[id]!.removeFirst(linkLog[id]!.count - 40) }
        log.info("link \(text, privacy: .public)")
        publish()
    }

    private var lastQuietNote: [String: Date] = [:]

    /// A line that would otherwise repeat with every packet: once a minute per contact and kind.
    private func noteLinkQuietly(_ id: IdentityID, kind: String, _ text: String) {
        let key = kind + id.bytes.hex
        guard Date().timeIntervalSince(lastQuietNote[key] ?? .distantPast) > 60 else { return }
        lastQuietNote[key] = Date()
        noteLink(id, text)
    }

    /// Why we can't send to a contact right now, in words.
    private func securingReason(_ contact: Contact) -> String {
        guard let session = directChannel(for: contact.id)?.session else { return "no session" }
        if padHolds(contact.id) { return "securing the link with the one-time pad" }
        if session.epoch > session.sendEpoch { return "waiting for \(contact.name) to confirm the new keys" }
        if !session.isQuantumSafe {
            if !kemWorks { return "the encryption self-test failed on this device" }
            return session.hasPendingOffer ? "waiting for \(contact.name) to answer the key exchange"
                                           : "starting the key exchange with \(contact.name)"
        }
        if contact.reachability.prekey == nil && contact.availableOneTimeKeys == 0 { return "no key from \(contact.name) yet" }
        return "securing the link with \(contact.name)"
    }

    // MARK: - Epoch confirmation (PROTOCOL.md §5.3)

    private var lastEpochConfirm: [IdentityID: Date] = [:]
    private var lastConfirmAsk: [IdentityID: Date] = [:]
    /// A silent push wakes their phone: at most every 30 minutes per contact.
    private var lastConfirmFar: [IdentityID: Date] = [:]

    /// Sends a confirmation HELLO: on the live link if there is one; otherwise to their last
    /// addresses, plus a silent push when it's the one right after a rekey (`force`), or while
    /// the app is open at most every 30 minutes. Never through the relay: an iCloud record shows
    /// a notification and wakes their phone, which would answer the same way.
    /// True when it went out on a live link (where they were heard in the last 30 s).
    @discardableResult
    private func deliverConfirmation(_ packet: Data, to contact: Contact, force: Bool) -> Bool {
        if let link = links[contact.senderID], isLinked(contact.senderID) {
            send(packet, via: link.endpoint)
            return true
        }
        sendAnyway(packet, to: contact)
        guard force || (isForeground && Date().timeIntervalSince(lastConfirmFar[contact.id] ?? .distantPast) > 1800)
        else { return false }
        lastConfirmFar[contact.id] = Date()
        if let apns, let wire = shield(packet) { apns.sendBackground(wire, to: contact) }
        return false
    }

    /// A HELLO under our current epoch, by every path including a silent push and the relay.
    /// The responder of a rekey can't send under the new epoch until something sealed under it
    /// arrives from us.
    /// `alsoAt`: where a packet of theirs under epoch 0 just came from, which is not taken as
    /// their address (`handleInbound`); one copy goes there too, unless the link already does.
    /// True when one was sent, and on a live link (the stuck-peer repair counts those).
    @discardableResult
    private func confirmEpoch(to contact: Contact, force: Bool = false, alsoAt path: PeerPath? = nil) -> Bool {
        guard force || Date().timeIntervalSince(lastEpochConfirm[contact.id] ?? .distantPast) > 30,
              let direct = directChannel(for: contact.id),
              let packet = helloPacket(replyRequested: false, keys: direct.keys, to: contact) else { return false }
        lastEpochConfirm[contact.id] = Date()
        noteLink(contact.id, "confirming epoch \(direct.keys.epoch) to them")
        if let path, links[contact.senderID]?.endpoint != path { send(packet, via: path) }
        return deliverConfirmation(packet, to: contact, force: force)
    }

    /// We're the responder and still unconfirmed: a HELLO asking for a reply. Their answer is
    /// sealed under the new epoch, which confirms it (and they confirm by every path when they
    /// see us behind, in `handleInbound`).
    private func askToConfirmEpoch(_ contact: Contact) {
        guard Date().timeIntervalSince(lastConfirmAsk[contact.id] ?? .distantPast) > 30 else { return }
        lastConfirmAsk[contact.id] = Date()
        noteLink(contact.id, "asked them to confirm epoch \(directChannel(for: contact.id)?.session?.epoch ?? 0)")
        guard let direct = directChannel(for: contact.id),
              let packet = helloPacket(replyRequested: true, keys: direct.keys, to: contact) else { return }
        deliverConfirmation(packet, to: contact, force: false)
    }

    // MARK: - One-time prekeys (PROTOCOL.md §3.2)

    private var lastOneTimeKeysSent: [IdentityID: Date] = [:]

    /// Hands a contact more of our one-time keys if they're running low. `theyHold`: what their
    /// latest HELLO says they have (nil: go by our own count).
    private func topUpOneTimeKeys(for contact: Contact, theyHold: Int?) {
        guard !state.watchPrimary,
              Date().timeIntervalSince(lastOneTimeKeysSent[contact.id] ?? .distantPast) > 30,
              let channel = directChannel(for: contact.id),
              channel.session?.isQuantumSafe == true, channel.keys.epoch >= 1,
              !padHolds(contact.id) else { return }
        let held = theyHold ?? prekeys.oneTime.outstanding(for: contact.id)
        guard held < OneTimeKeyStore.lowWater else { return }
        let keys = prekeys.oneTime.issue(to: contact.id, count: OneTimeKeyStore.target - held)
        guard !keys.isEmpty,
              let packet = try? builder.seal(.oneTimeKeys,
                                             plaintext: OneTimeKeyBatch(timestamp: currentTimestamp(), keys: keys).encoded,
                                             keys: channel.keys) else { return }
        lastOneTimeKeysSent[contact.id] = Date()
        saveOneTimeKeys()
        // Live or to their last addresses, never the relay: an iCloud record shows a
        // notification and wakes their phone. Until these arrive they use the signed prekey.
        sendAnyway(packet, to: contact)
    }

    /// BURST_START details by burst, needed when reception begins.
    private var pendingBurstInfo: [MessageID: BurstStart] = [:]
    private var pendingRoutes: [MessageID: Route] = [:]

    private func handleHello(_ hello: Hello, from sender: SenderID, endpoint: PeerPath?) {
        guard let i = contactsBySender[sender] else { return }
        if state.contacts[i].apply(hello: hello) { save() }
        let contact = state.contacts[i]
        let quiet = hello.isDoNotDisturb ? PeerQuiet(id: contact.id, breaksThrough: hello.recipientBreaksThrough) : nil
        if state.peerQuiet.first(where: { $0.id == contact.id }) != quiet {
            state.peerQuiet.removeAll { $0.id == contact.id }
            if let quiet { state.peerQuiet.append(quiet) }
            save()
        }
        if hello.sendsReceipts { receiptSenders.insert(sender) } else { receiptSenders.remove(sender) }
        if !hello.isAway {
            rekeyIfDue(contact)
            topUpOneTimeKeys(for: contact, theyHold: hello.heldOneTimeKeys.map(Int.init))
        }
        if hello.isReceipt || hello.isAway { lastReceipt[sender] = Date() }
        // A text or picture counts as delivered on a real receipt only, never on going away.
        if hello.isReceipt { contentReceiptAt[sender] = Date() }
        if hello.isAway {
            // Their app went to the background: its sockets are about to go quiet. Reach it by
            // push or relay from now on, until it says hello again.
            links[sender] = nil
            if let t = tx, t.delivered.contains(sender) {
                tx?.delivered.remove(sender)
                if let current = tx { wake(contact, for: current) }
            }
            publishIfOnlineChanged()
            return
        }
        if endpoint != nil, hello.isReceipt, let watch = receiptWatch, watch.members.contains(sender) {
            receiptWatch = nil
            if Date().timeIntervalSince(watch.endedAt) <= PTTEngine.deliveredBeepWindow { playDeliveredBeep() }
        }
        if hello.wantsReply {
            // Reached by push in the background (someone opened our channel): stay reachable a
            // while, so their first press comes straight through.
            if endpoint == nil, !isForeground { startLinger() }
            // Over UDP we reply on the same path. A HELLO relayed by push has no path, so punch
            // towards every candidate it lists (PROTOCOL.md §8.2).
            sendHello(to: contact, replyRequested: endpoint == nil,
                      endpoints: endpoint.map { [$0] } ?? [],
                      candidates: endpoint == nil ? hello.reachability.candidates : [])
        }
    }

    private func noteHeard(_ sender: SenderID, at endpoint: PeerPath) {
        let wasLinked = isLinked(sender)
        links[sender] = PeerLink(endpoint: endpoint, lastHeard: Date())
        lastPath[sender] = endpoint
        guard !wasLinked, let contact = self.contact(sender) else { return }
        deliverBacklog(to: sender)
        deliverContent(to: sender)
        // Re-offer group invites: cheap, idempotent, and covers members who were offline.
        for channel in state.channels where channel.kind == .group && channel.members.contains(contact.id) {
            sendInvite(channel, to: contact)
        }
        publishIfOnlineChanged()
    }

    /// Bursts we recently started playing, so a late BURST_END still gets its receipt.
    private var recentlyPlayed: [MessageID] = []

    private func startReception(channelID: ChannelID, burst: MessageID, sender: SenderID) {
        recentlyPlayed = Array((recentlyPlayed + [burst]).suffix(16))
        stopReception(playEndTone: false)
        guard let channel = self.channel(channelID), let contact = self.contact(sender) else { return }
        let start = pendingBurstInfo.removeValue(forKey: burst)
        let route = pendingRoutes.removeValue(forKey: burst) ?? .internet
        pendingBurstInfo.removeAll()
        pendingRoutes.removeAll()
        let talker = channel.kind == .group ? "\(contact.name) · \(channel.name)" : contact.name
        var r = Reception(channel: channel, burst: burst, sender: sender, talker: talker, route: route)
        r.frameMilliseconds = Int(start?.frameMilliseconds ?? 20)
        r.codec = start?.codec ?? .opus
        r.sampleRate = start?.sampleRate ?? 48_000
        r.allowsReplay = start?.allowsReplay ?? false
        for (index, frames) in earlyVoice.take(burst) {
            for (offset, frame) in frames.enumerated() { r.jitter.insert(index: index + UInt32(offset), frame: frame) }
        }
        pendingWake = nil
        if holds(sender) {
            // Do Not Disturb: no tone, no audio session, no talker on screen; just record it.
            r.held = true
            rx = r
            startPlayout()
            publish()
            return
        }
        rx = r
        audio.beginPlayback(codec: start?.codec ?? .opus, sampleRate: start?.sampleRate ?? 48_000,
                            frameMilliseconds: start?.frameMilliseconds ?? 20)
        if usesPushToTalk {
            ptt.setActiveRemoteParticipant(talker)   // iOS then activates audio → audioDidActivate
        } else if !audioActive {
            startManualAudio()
        }
        // The receive tone plays when the voice is ready to follow it (playoutTick).
        rx?.toneDue = true
        startPlayout()
        publish()
    }

    private func stopReception(playEndTone: Bool = true) {
        guard let finished = rx else { return }
        rx = nil
        if finished.isReplay {
            if let id = finished.heldID, playEndTone {
                // Played to the end: it's been heard, so it goes.
                diskCache = nil
                RelayInbox.removeHeld(id)
                heldQueue.removeAll { $0.id == id }
            }
            finishStop(playEndTone: playEndTone && finished.heldID == nil)
            if finished.heldID != nil {
                queue.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.playNextHeld() }
            }
            return
        }
        processor.forgetBurst(sender: finished.sender, burst: finished.burst)
        if finished.held {
            playoutTimer?.cancel()
            playoutTimer = nil
            let seconds = Double(finished.recorded.count * finished.frameMilliseconds) / 1000
            if !finished.recorded.isEmpty {
                diskCache = nil
                RelayInbox.hold(.init(id: UUID().uuidString, date: Date(), talker: finished.talker,
                                      channel: displayName(of: finished.channel), seconds: seconds, source: .frames,
                                      codec: finished.codec.rawValue, sampleRate: finished.sampleRate,
                                      frameMilliseconds: UInt8(clamping: finished.frameMilliseconds),
                                      sender: finished.sender),
                                audio: RelayInbox.encodeFrames(finished.recorded))
                logTransfer(TransferRecord(date: Date(), outgoing: false, channel: displayName(of: finished.channel),
                                           seconds: seconds,
                                           legs: [.init(peer: self.contact(finished.sender)?.name ?? "?", route: finished.route,
                                                        reason: "held · Do Not Disturb")],
                                           channelID: finished.channel.id))
            }
            if !relayQueue.isEmpty {
                queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.playNextRelayed() }
            }
            publish()
            return
        }
        if finished.framesPlayed > 0 {
            // Only the latest message is kept; its audio only if the talker allowed replay.
            diskCache = nil
            RelayInbox.saveLastReceived(.init(date: Date(), talker: finished.talker,
                                              channel: displayName(of: finished.channel),
                                              seconds: Double(finished.framesPlayed * finished.frameMilliseconds) / 1000,
                                              replayable: finished.allowsReplay, source: .frames,
                                              codec: finished.codec.rawValue, sampleRate: finished.sampleRate,
                                              frameMilliseconds: UInt8(clamping: finished.frameMilliseconds)),
                                        audio: finished.allowsReplay ? RelayInbox.encodeFrames(finished.recorded) : nil)
            logTransfer(TransferRecord(date: Date(), outgoing: false, channel: displayName(of: finished.channel),
                                       seconds: Double(finished.framesPlayed * finished.frameMilliseconds) / 1000,
                                       legs: [.init(peer: self.contact(finished.sender)?.name ?? "?", route: finished.route)],
                                       channelID: finished.channel.id))
        }
        finishStop(playEndTone: playEndTone)
    }

    private func finishStop(playEndTone: Bool) {
        // Relayed messages play one after another.
        if !relayQueue.isEmpty {
            queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.playNextRelayed() }
        }
        playoutTimer?.cancel()
        playoutTimer = nil
        audio.endPlayback()
        if playEndTone && audioActive && state.settings.rogerBeep { audio.play(.endOfTransmission) }
        // In the background, a reply is likely: stay reachable for a while.
        if !isForeground && tx == nil { startLinger() }
        if usesPushToTalk && tx == nil {
            // Give any end tone a moment before iOS tears the audio session down.
            queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.rx == nil, self.tx == nil else { return }
                self.ptt.setActiveRemoteParticipant(nil)
            }
        }
        publish()
    }

    /// Voice waits (buffering) until the receive tone has finished.
    private var playoutHold = Date.distantPast

    private func playIncomingTone() {
        audio.play(.incoming)
        playoutHold = Date().addingTimeInterval(ToneSynth.duration(of: .incoming))
    }

    private func startPlayout() {
        playoutTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.playoutTick() }
        timer.resume()
        playoutTimer = timer
    }

    /// The longest `recorded` grows: the longest burst at 20 ms frames, with slack.
    static let maxRecordedFrames = Int(maxBurstDuration * 1000 / 20) + 500

    private func playoutTick() {
        if let r = rx, r.draining, let deadline = r.drainDeadline, Date() > deadline {
            stopReception(playEndTone: !r.held)
            return
        }
        // Until iOS hands us the audio session, keep buffering: the listener hears the burst
        // time-shifted rather than clipped.
        if var r = rx, r.held {
            // Held: drain the jitter buffer at the normal pace, recording instead of playing.
            let pulled = r.jitter.pull()
            switch pulled {
            case .frame(let frame): if r.recorded.count < PTTEngine.maxRecordedFrames { r.recorded.append(frame) }
            case .missing: if r.recorded.count < PTTEngine.maxRecordedFrames { r.recorded.append(nil) }
            case .waiting: break
            case .finished:
                rx = r
                stopReception(playEndTone: false)
                return
            }
            rx = r
            return
        }
        guard audioActive, Date() >= playoutHold, var r = rx else { return }
        if r.toneDue {
            // Tone, then voice, with no silence between: wait until enough audio is buffered
            // to play straight through (or the message has ended).
            guard r.jitter.bufferedCount >= r.jitter.targetFrames || r.draining else { return }
            rx?.toneDue = false
            playIncomingTone()
            return
        }
        if let pcm = r.pcm {
            if let ends = r.pcmEnds {
                if Date() >= ends { stopReception() }
            } else {
                rx?.pcmEnds = Date().addingTimeInterval(audio.playBuffers(pcm) + 0.2)
            }
            return
        }
        let pulled = r.jitter.pull()
        rx = r
        switch pulled {
        case .frame(let frame):
            audio.playFrame(frame)
            rx?.framesPlayed += 1
            if r.allowsReplay && !r.isReplay && r.recorded.count < PTTEngine.maxRecordedFrames { rx?.recorded.append(frame) }
        case .missing:
            audio.playFrame(nil)
            rx?.framesPlayed += 1
            if r.allowsReplay && !r.isReplay && r.recorded.count < PTTEngine.maxRecordedFrames { rx?.recorded.append(nil) }
        case .waiting: break
        case .finished: stopReception()
        }
    }

    // MARK: - Replay

    /// Plays the last message received again: only the latest, only if its talker allowed it,
    /// and only for an hour. Always the whole message.
    func replayLast() {
        queue.async { [self] in
            guard rx == nil, tx == nil, let last = RelayInbox.replayableLast() else { return }
            let info = last.info
            if !playStored(talker: "Replay · " + info.talker, channelName: info.channel, source: info.source,
                           audio: last.audio, codec: info.codec, sampleRate: info.sampleRate,
                           frameMilliseconds: info.frameMilliseconds, heldID: nil) {
                emit(.message("That message can't be replayed any more"))
            }
        }
    }

    /// Erases received audio still on this device now: decoded notification sounds and the
    /// replay copy.
    func burnReceivedAudio() {
        queue.async { [self] in
            RelayInbox.burnReceivedAudio()
            diskCache = nil
            publish()
            emit(.message("Received audio erased from this iPhone"))
        }
    }

    // MARK: - Do Not Disturb

    /// Whether a message from this sender is held rather than played right now.
    private func holds(_ sender: SenderID) -> Bool {
        guard let until = state.settings.quietUntil, until > Date() else { return false }
        guard let contact = contact(sender) else { return true }
        return !state.settings.priorityContacts.contains(contact.id)
    }

    private var isQuiet: Bool { state.settings.quietUntil.map { $0 > Date() } ?? false }

    /// Turns Do Not Disturb on until a moment (`distantFuture`: until turned off), or off (nil).
    func setDoNotDisturb(until: Date?) {
        queue.async { [self] in
            state.settings.quietUntil = until.flatMap { $0 > Date() ? $0 : nil }
            save()
            quietChanged()
            scheduleQuietEndNotice()
        }
    }

    func setPriority(_ id: IdentityID, _ priority: Bool) {
        queue.async { [self] in
            state.settings.priorityContacts.removeAll { $0 == id }
            if priority { state.settings.priorityContacts.append(id) }
            save()
            syncQuiet()
            if isQuiet, let contact = contact(id: id) {
                sendHello(to: contact, replyRequested: false, endpoints: links[contact.senderID].map { [$0.endpoint] } ?? [],
                          candidates: contact.reachability.candidates)
            }
        }
    }

    /// Plays every held message, oldest first, each deleted once it has played through.
    func playHeld() {
        queue.async { [self] in
            heldQueue = RelayInbox.heldMessages()
            heldAutoplayPending = false
            playNextHeld()
        }
    }

    func discardHeld() {
        queue.async { [self] in
            diskCache = nil
            for item in RelayInbox.heldMessages() { RelayInbox.removeHeld(item.id) }
            heldQueue = []
            publish()
        }
    }

    private func playNextHeld() {
        guard rx == nil, tx == nil else { return }
        while let next = heldQueue.first {
            guard let audioData = RelayInbox.heldAudio(next),
                  playStored(talker: "Held · " + next.talker, channelName: next.channel, source: next.source,
                             audio: audioData, codec: next.codec, sampleRate: next.sampleRate,
                             frameMilliseconds: next.frameMilliseconds, heldID: next.id) else {
                diskCache = nil
                RelayInbox.removeHeld(next.id)
                heldQueue.removeFirst()
                continue
            }
            return
        }
        publish()
    }

    /// Do Not Disturb turned on or off (or its time ran out): tell contacts, share with the
    /// notification extension, and play what was held once it's over.
    private func quietChanged() {
        // Ran out while the app wasn't running: clear it, and play what was held when we can.
        if let until = state.settings.quietUntil, until <= Date() {
            state.settings.quietUntil = nil
            save()
            if !RelayInbox.heldMessages().isEmpty { heldAutoplayPending = true }
        }
        let quiet = isQuiet
        syncQuiet()
        if wasQuiet != quiet {
            wasQuiet = quiet
            announceReachability()
            if !quiet, !RelayInbox.heldMessages().isEmpty {
                heldAutoplayPending = true
                if isForeground { playHeld() }
            }
            if !quiet { openKeptPadTexts(cameToScreen: false) }
        }
        publish()
    }

    private func syncQuiet() {
        let priority = state.settings.priorityContacts.compactMap { id in contact(id: id)?.senderID.bytes }
        RelayInbox.saveQuiet(.init(until: isQuiet ? state.settings.quietUntil : nil, priority: priority))
    }

    /// A reminder when a timed Do Not Disturb ends (the app can't start playing by itself in the
    /// background): tap it and the held messages play.
    private func scheduleQuietEndNotice() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["dnd-end"])
        guard let until = state.settings.quietUntil, until != .distantFuture, until > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = "Do Not Disturb is over"
        content.body = "Tap to hear any messages that were held."
        content.threadIdentifier = "held"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: until.timeIntervalSinceNow, repeats: false)
        center.add(UNNotificationRequest(identifier: "dnd-end", content: content, trigger: trigger))
    }

    /// Plays a stored message (replay or held) through the normal playback path.
    private func playStored(talker: String, channelName: String, source: RelayInbox.LastReceived.Source, audio data: Data,
                            codec codecID: UInt8, sampleRate: UInt32, frameMilliseconds: UInt8, heldID: String?) -> Bool {
        let channel = state.channels.first { displayName(of: $0) == channelName }
            ?? state.settings.selectedChannel.flatMap { self.channel($0) } ?? state.channels.first
        guard let channel else { return false }
        let nobody = try! SenderID(bytes: Data(count: 8))
        var r = Reception(channel: channel, burst: .random(), sender: nobody, talker: talker, route: .internet)
        r.isReplay = true
        r.heldID = heldID
        switch source {
        case .frames:
            let frames = RelayInbox.decodeFrames(data)
            guard !frames.isEmpty, let codec = VoiceCodecID(rawValue: codecID) else { return false }
            r.frameMilliseconds = Int(frameMilliseconds == 0 ? 20 : frameMilliseconds)
            r.jitter = JitterBuffer(capacity: frames.count + 1)
            for (i, frame) in frames.enumerated() {
                if let frame { r.jitter.insert(index: UInt32(i), frame: frame) }
            }
            r.jitter.markEnded(frameCount: UInt32(frames.count))
            audio.beginPlayback(codec: codec, sampleRate: sampleRate, frameMilliseconds: UInt8(clamping: r.frameMilliseconds))
        case .relay:
            guard let sync = RelayInbox.loadSnapshot(),
                  let message = RelayInbox.open(data, with: sync, maxSeconds: .greatestFiniteMagnitude),
                  !message.buffers.isEmpty else { return false }
            r.pcm = message.buffers
        }
        rx = r
        if usesPushToTalk {
            ptt.setActiveRemoteParticipant(talker)
            if audioActive { playIncomingTone() }
        } else {
            if !audioActive { startManualAudio() }
            playIncomingTone()
        }
        startPlayout()
        publish()
        return true
    }

    // MARK: - Floor outputs

    private func apply(_ outputs: [FloorControl.Output], draining: Bool = false) {
        for output in outputs {
            switch output {
            case .transmitGranted(let channel, let burst, let timestamp):
                startTransmission(channelID: channel, burst: burst, timestamp: timestamp)
            case .busy:
                audio.play(.busy)
                emit(.busy)
            case .transmitEnded(_, _, let preempted):
                if preempted {
                    endBurst()
                    if usesPushToTalk { ptt.stopTransmitting() }
                    audio.play(.busy)
                    emit(.preempted)
                }
            case .receiveStarted(let channel, let burst, let sender):
                startReception(channelID: channel, burst: burst, sender: sender)
            case .receiveEnded:
                if !draining { stopReception() }
            }
        }
    }

    // MARK: - Wake (listener side)

    /// Runs synchronously inside PushToTalk's push callback. Returns the name to display.
    private func handleWakePush(_ payload: [String: Any]) -> String? {
        if state.watchPrimary {
            // The watch has taken over: don't play here.
            queue.async { [weak self] in self?.ptt.setActiveRemoteParticipant(nil) }
            return nil
        }
        transport.start()
        guard let wire = APNsRequest.packet(fromPayload: payload), let inbound = openWakePush(wire),
              case .wake(let wake) = inbound.message,
              let contact = self.contact(inbound.header.senderID) else {
            log.notice("Rejected an unauthenticated wake push")
            queue.async { [weak self] in self?.ptt.setActiveRemoteParticipant(nil) }
            return nil
        }
        let talker = inbound.channel.kind == .group ? "\(contact.name) · \(inbound.channel.name)" : contact.name
        lastWakeReceived = Date()
        if holds(inbound.header.senderID) {
            // Do Not Disturb (they didn't know yet): iOS needs a talker, but let it go at once;
            // the message is held when it arrives. Tell them, so they stop waking us.
            respondToWake(wake, from: contact)
            queue.async { [weak self] in self?.ptt.setActiveRemoteParticipant(nil) }
            return talker
        }
        respondToWake(wake, from: contact)
        // Stay awake (PushToTalk keeps our audio session and runtime while the talker is shown)
        // long enough for a whole burst: if no direct path appears, e.g. both phones on cellular,
        // the talker leaves it in the relay when they release, and we play it as soon as it lands.
        pendingWake = (talker, Date().addingTimeInterval(PTTEngine.maxBurstDuration + 20))
        return talker
    }

    /// A pushed WAKE: shielded like everything else, or it isn't opened.
    private func openWakePush(_ wire: Data) -> InboundPacket? {
        guard let packet = unshield(wire) else { return nil }
        return try? processor.process(packet, channelLookup: { [self] in channel($0) },
                                      memberLookup: { [self] in contact($0)?.identity },
                                      pairSecret: pairSecrets)
    }

    /// Punch towards the talker and tell them where we are (PROTOCOL.md §8.2).
    private func respondToWake(_ wake: Wake, from contact: Contact) {
        if let apns, let channel = self.directChannel(for: contact.id),
           let packet = helloPacket(replyRequested: true, keys: channel.keys, to: contact),
           let wire = shield(packet) {
            apns.sendBackground(wire, to: contact)
        }
        for attempt in 0..<20 {
            queue.asyncAfter(deadline: .now() + .milliseconds(250 * attempt)) { [weak self] in
                guard let self, !self.isLinked(contact.senderID) || attempt == 0 else { return }
                self.sendHello(to: contact, replyRequested: true, endpoints: [], candidates: wake.candidates)
            }
        }
    }

    // MARK: - Contacts and groups

    func addContact(uri: String) throws {
        let card = try ContactCard(uri: uri)
        queue.async { [self] in
            if isBlocked(card.id) {
                emit(.message("\(card.name.isEmpty ? "This person" : card.name) is blocked. Unblock them in Settings › Blocked people first."))
                return
            }
            addContact(card)
        }
    }

    /// `forwarded`: the card came from someone else (a group invite). Its relay inbox was meant
    /// for whoever it was first given to, so it isn't used: they send us their own.
    private func addContact(_ card: ContactCard, announce: Bool = true, forwarded: Bool = false) {
        guard card.id != identity.id, !isBlocked(card.id) else { return }
        if let i = state.contacts.firstIndex(where: { $0.id == card.id }) {
            let mailbox = state.contacts[i].reachability.relayMailbox
            state.contacts[i].apply(card: card)
            if forwarded { state.contacts[i].reachability.relayMailbox = mailbox }
        } else {
            var contact = Contact(card: card)
            if forwarded { contact.reachability.relayMailbox = nil }
            state.contacts.append(contact)
            if let direct = try? Channel.direct(local: identity, peer: card), channelIndex[direct.id] == nil {
                state.channels.append(direct)
            }
            if state.settings.selectedChannel == nil { state.settings.selectedChannel = self.directChannel(for: card.id)?.id }
        }
        save()
        if announce, let contact = self.contact(id: card.id) {
            sendHello(to: contact, replyRequested: true, endpoints: [], candidates: contact.reachability.candidates)
        }
    }

    func removeContact(_ id: IdentityID) {
        queue.async { [self] in
            guard contact(id: id) != nil else { return }
            dropContact(id)
        }
    }

    /// Takes someone out of everything: contacts, our private channel, the one-time keys we
    /// issued them, and every talk group we share (as a removal with a rekey, like
    /// `removeMember`, so a member who missed it doesn't put them back).
    private func dropContact(_ id: IdentityID) {
        let sender = id.senderID
        state.contacts.removeAll { $0.id == id }
        state.channels.removeAll { $0.kind == .direct && $0.members == [id] }
        state.settings.priorityContacts.removeAll { $0 == id }
        state.peerQuiet.removeAll { $0.id == id }
        state.linkResets.removeAll { $0.id == id }
        // Their one-time pad goes with them (PADLINK.md §6.5), and so does what was read with it.
        vault.delete(for: id)
        state.pads.removeAll { $0.id == id }
        padMessages.removeAll { $0.from == id }
        padUntidy.remove(id)
        padOfferOnDisk[id] = nil
        lastRefusedRestart[id] = nil
        lagging[id] = nil
        offersAnswered[id] = nil
        acceptOnDisk[id] = nil
        restartsWaiting[id] = nil
        prekeys.oneTime.revoke(id)   // the keys we issued them: nobody else may use them
        saveOneTimeKeys()
        links[sender] = nil
        lastPath[sender] = nil
        lastReceipt[sender] = nil
        receiptSenders.remove(sender)
        // A burst of theirs still playing stops now, and messages held for them under Do Not
        // Disturb won't play later.
        if let r = rx, r.sender == sender, !r.isReplay, r.heldID == nil { stopReception(playEndTone: false) }
        heldQueue.removeAll { $0.sender == sender }
        for item in RelayInbox.heldMessages() where item.sender == sender {
            RelayInbox.removeHeld(item.id)
            diskCache = nil
        }
        save()
        for i in state.channels.indices where state.channels[i].kind == .group && state.channels[i].members.contains(id) {
            removeFromGroup(at: i, member: id)
        }
    }

    // MARK: - Blocking

    private func isBlocked(_ id: IdentityID) -> Bool { state.blocked.contains { $0.id == id } }

    /// Blocks someone until `unblock`: they're dropped as a contact and from every group we
    /// share, and nothing they send is accepted by any path (live, push or relay, either
    /// protocol; the extension and the watch get the list too). They aren't told. They can't
    /// come back by link, by someone's group invite, or by scanning one of our group codes.
    func block(_ id: IdentityID) {
        queue.async { [self] in blockNow(id, name: nil) }
    }

    /// Blocks whoever sent a join request, which is also turned down for good.
    func blockJoinRequest(_ requestID: Data) {
        queue.async { [self] in
            guard let held = heldJoins.first(where: { $0.key == requestID }) else { return }
            heldJoins.removeAll { $0.key == requestID }
            state.deniedJoins = Array((state.deniedJoins + [requestID]).suffix(100))
            if isBlocked(held.card.id) { save() } else { blockNow(held.card.id, name: held.card.name) }
        }
    }

    /// Lets them be added again (they still have to pair with us, send their link, or scan a
    /// group code of ours; the join requests we turned down are forgotten with the block).
    func unblock(_ id: IdentityID) {
        queue.async { [self] in
            state.blocked.removeAll { $0.id == id }
            state.deniedJoins.removeAll { Data($0.suffix(id.bytes.count)) == id.bytes }
            save()
        }
    }

    private static let maxBlocked = 500

    private func blockNow(_ id: IdentityID, name: String?) {
        guard id != identity.id, !isBlocked(id) else { return }
        guard state.blocked.count < PTTEngine.maxBlocked else {
            emit(.message("The blocked list is full (\(PTTEngine.maxBlocked)). Unblock someone first."))
            return
        }
        let known = contact(id: id)?.name ?? name ?? ""
        let shown = known.isEmpty ? "Someone" : known
        state.blocked.append(BlockedPerson(id: id, name: shown, date: Date()))
        heldJoins.removeAll { $0.card.id == id }
        state.pendingJoins = pendingJoinCodes.filter { $0.inviter.id != id }.map(\.encoded)
        dropContact(id)   // saves, which also rebuilds `blockedSenders`
        emit(.message("\(shown) is blocked"))
    }

    func createGroup(name: String, members: [IdentityID]) {
        queue.async { [self] in
            let members = members.filter { !isBlocked($0) && contact(id: $0) != nil }
            let channel = Channel(kind: .group, name: name, keys: .newGroup(), members: members)
            state.channels.append(channel)
            state.settings.selectedChannel = channel.id
            save()
            for member in members { if let contact = self.contact(id: member) { sendInvite(channel, to: contact) } }
        }
    }

    /// Renames a talk group for everyone in it: the members get the new name with the same key
    /// (an invite at the same epoch, which only updates the group).
    func renameGroup(_ id: ChannelID, to newName: String) {
        queue.async { [self] in
            let name = newName.trimmingCharacters(in: .whitespacesAndNewlines).utf8Prefix(maxBytes: 64)
            guard !name.isEmpty, let i = channelIndex[id], state.channels[i].kind == .group,
                  state.channels[i].name != name else { return }
            state.channels[i].name = name
            if state.settings.selectedChannel == id { ptt.setDescriptorName(name) }
            save()
            publish()
            let group = state.channels[i]
            for member in group.members {
                if let contact = self.contact(id: member) { sendInvite(group, to: contact) }
            }
        }
    }

    func leaveGroup(_ id: ChannelID) {
        queue.async { [self] in
            guard let channel = self.channel(id), channel.kind == .group else { return }
            let leave = GroupLeave(timestamp: currentTimestamp(), groupID: id)
            for member in channel.members {
                // Only under a post-quantum epoch: sealed under epoch 0 it would name the group
                // under the static keys, and they'd drop it anyway. A member we have no such
                // link with yet hears it when they next invite us (`refuseLeftGroup`).
                guard let contact = self.contact(id: member), let direct = self.directChannel(for: member),
                      direct.keys.epoch >= 1, !padHolds(member),
                      let packet = try? builder.seal(.groupLeave, plaintext: leave.encoded, keys: direct.keys) else { continue }
                sendAnyway(packet, to: contact)
            }
            state.channels.removeAll { $0.id == id }
            state.leftGroups = Array((state.leftGroups.filter { $0 != id } + [id]).suffix(100))
            if state.settings.selectedChannel == id { state.settings.selectedChannel = state.channels.first?.id }
            save()
        }
    }

    private var lastLeaveReply: [String: Date] = [:]

    /// An invite for a group we left: not for us. Tell the sender again (they missed it, or an
    /// old invite was still in the relay), at most once an hour per sender and group.
    private func refuseLeftGroup(_ id: ChannelID, from inviter: Contact) {
        noteLink(inviter.id, "ignored an invite to a group we left")
        let key = id.bytes.hex + inviter.id.bytes.hex
        guard Date().timeIntervalSince(lastLeaveReply[key] ?? .distantPast) > 3600,
              let direct = directChannel(for: inviter.id), direct.keys.epoch >= 1, !padHolds(inviter.id) else { return }
        lastLeaveReply[key] = Date()
        let leave = GroupLeave(timestamp: currentTimestamp(), groupID: id)
        guard let packet = try? builder.seal(.groupLeave, plaintext: leave.encoded, keys: direct.keys) else { return }
        sendAnyway(packet, to: inviter)
    }

    /// Removes someone from a talk group and replaces the group key, sent only to who's left.
    /// They can't hear new messages anyway (each message key is sealed per member), but the new
    /// key also locks them out of the group's wake-ups and metadata.
    func removeMember(_ member: IdentityID, from groupID: ChannelID) {
        queue.async { [self] in
            guard let i = channelIndex[groupID], state.channels[i].kind == .group,
                  state.channels[i].members.contains(member) else { return }
            let name = contact(id: member)?.name ?? "They"
            removeFromGroup(at: i, member: member)
            emit(.message("\(name) can no longer hear \(state.channels[i].name)"))
        }
    }

    /// Takes a member out of a group: remembered as a removal (PROTOCOL.md §5.2), so a member
    /// who missed it doesn't put them back, and rekeyed for everyone left.
    private func removeFromGroup(at i: Int, member: IdentityID) {
        state.channels[i].members.removeAll { $0 == member }
        let removal = GroupRemoval(member: member, epoch: state.channels[i].keys.epoch &+ 1)
        state.channels[i].removed = Array(((state.channels[i].removed ?? []).filter { $0.member != member } + [removal])
            .suffix(GroupRemoval.maxKept))
        rekeyGroup(at: i)
    }

    /// A new group key at the next epoch, sealed to every remaining member.
    private func rekeyGroup(at i: Int) {
        let old = state.channels[i].keys
        // Epochs only go up (a wrapped one would be refused by everyone): at the last one the
        // group can't be rekeyed, and needs to be made again.
        guard old.epoch < UInt16.max else {
            log.error("A talk group reached its last epoch")
            save()   // the member list may just have changed (removeFromGroup)
            return
        }
        state.channels[i].previousKeys = old
        state.channels[i].keys = old.rekeyed()
        state.channels[i].keyAuthor = nil
        save()
        let group = state.channels[i]
        for member in group.members {
            if let contact = self.contact(id: member) { sendInvite(group, to: contact) }
        }
    }

    /// Our session with a contact just became post-quantum (its first epoch past 0 after a start
    /// or restart; not every rekey after that): re-offer the groups we share, whose invites
    /// waited for it.
    private func sessionSecured(with contact: Contact) {
        for channel in state.channels where channel.kind == .group && channel.members.contains(contact.id) {
            sendInvite(channel, to: contact)
        }
    }

    private func sendInvite(_ channel: Channel, to contact: Contact) {
        guard let direct = self.directChannel(for: contact.id), let mine = try? myCard(for: contact) else { return }
        var cards = [mine]
        for member in channel.members {
            if let c = self.contact(id: member), let card = try? ContactCard(encoded: c.cardData) { cards.append(card) }
        }
        let invite = GroupInvite(timestamp: currentTimestamp(), name: channel.name, keys: channel.keys, memberCards: cards,
                                 removed: channel.removed ?? [])
        let messageID = MessageID.random()
        // The group key only ever travels under a post-quantum session; until ours with this
        // contact is ready, the invite waits (it's re-sent once the exchange completes).
        // (Nor to a contact whose one-time pad is established but not yet mixed into the session:
        // PADLINK.md §7.3 rule 2. It is re-sent once the link is pad-seeded.)
        guard !padHolds(contact.id), let session = direct.session, session.isQuantumSafe,
              let epoch = session.keys(forEpoch: session.sendEpoch), epoch.epoch >= 1,
              let target = SealTarget(identity: contact.identity, oneTimeKey: nil, prekey: contact.reachability.prekey,
                                      epoch: epoch, allowStatic: true) else {
            rekeyIfDue(contact)
            return
        }
        guard let plaintext = try? invite.sealed(for: target, messageID: messageID),
              let packet = try? builder.seal(.groupInvite, plaintext: plaintext, keys: direct.keys,
                                             messageID: messageID) else { return }
        if links[contact.senderID] != nil {
            sendAnyway(packet, to: contact)
        } else {
            deliverAnyway(packet, to: contact)
        }
    }

    // MARK: - Talk-group QR codes (PROTOCOL.md §6.5)

    private var liveJoinCodes: [GroupJoinCode] {
        state.joinCodes.compactMap { try? GroupJoinCode(encoded: $0) }.filter { !$0.isExpired }
    }

    /// A QR code that lets whoever scans it ask to join `groupID`, valid for a day. Reuses the
    /// current code unless `fresh`, which also retires every earlier code for the group.
    func groupJoinURI(for groupID: ChannelID, fresh: Bool = false,
                      completion: @escaping (_ uri: String?, _ expires: Date?) -> Void) {
        queue.async { [self] in
            var result: GroupJoinCode?
            defer {
                let uri = result?.uri
                let expires = result.map { Date(timeIntervalSince1970: Double($0.expires) / 1000) }
                DispatchQueue.main.async { completion(uri, expires) }
            }
            guard let channel = self.channel(groupID), channel.kind == .group, let mine = try? myCard() else { return }
            var codes = liveJoinCodes
            if fresh { codes.removeAll { $0.groupID == groupID } }
            let soon = Date().addingTimeInterval(3600)
            if let i = codes.lastIndex(where: { $0.groupID == groupID && !$0.isExpired(at: soon) }) {
                // Same code, but with our current addresses and push tokens in it.
                let existing = codes[i]
                codes[i] = GroupJoinCode(groupID: groupID, groupName: channel.name, inviter: mine,
                                         secret: existing.secret, expires: existing.expires)
                result = codes[i]
            } else {
                let expires = currentTimestamp(Date().addingTimeInterval(GroupJoinCode.lifetime))
                let code = GroupJoinCode(groupID: groupID, groupName: channel.name, inviter: mine, expires: expires)
                codes.append(code)
                result = code
            }
            state.joinCodes = codes.map(\.encoded)
            save()
        }
    }

    /// Adds a contact to a talk group and sends the group key to everyone, the newcomer included
    /// (e.g. after pairing face to face from the group's invite screen).
    func addMember(_ id: IdentityID, toGroup groupID: ChannelID) {
        queue.async { [self] in
            guard let i = channelIndex[groupID], state.channels[i].kind == .group, id != identity.id,
                  let newcomer = contact(id: id) else { return }
            if !state.channels[i].members.contains(id) {
                state.channels[i].members.append(id)
                save()
            }
            if readmit(id, at: i) {
                emit(.message("\(newcomer.name) added to \(state.channels[i].name)"))
                return
            }
            let group = state.channels[i]
            for member in group.members {
                if let contact = self.contact(id: member) { sendInvite(group, to: contact) }
            }
            emit(.message("\(newcomer.name) added to \(group.name)"))
        }
    }

    /// Stops every code for a group from working.
    func retireJoinCodes(for groupID: ChannelID) {
        queue.async { [self] in
            state.joinCodes = liveJoinCodes.filter { $0.groupID != groupID }.map(\.encoded)
            save()
        }
    }

    /// We scanned a group code: add the inviter and ask them to add us.
    func joinGroup(uri: String) throws {
        let code = try GroupJoinCode(uri: uri)
        queue.async { [self] in
            guard !code.isExpired else {
                emit(.message("That group code has expired. Ask for a new one."))
                return
            }
            if channel(code.groupID) != nil {
                emit(.message("You're already in \(code.groupName)"))
                return
            }
            if isBlocked(code.inviter.id) {
                emit(.message("\(code.inviter.name.isEmpty ? "The inviter" : code.inviter.name) is blocked. Unblock them in Settings › Blocked people first."))
                return
            }
            // Scanning the code again is how someone rejoins a group they left.
            state.leftGroups.removeAll { $0 == code.groupID }
            // The inviter becomes a contact (their phone sends us the group key), but the group,
            // not their private channel, is what we're after: keep the selection as it was.
            let selected = state.settings.selectedChannel
            addContact(code.inviter)
            state.settings.selectedChannel = selected
            var pending = pendingJoinCodes.filter { $0.groupID != code.groupID }
            pending.append(code)
            state.pendingJoins = pending.map(\.encoded)
            save()
            sendJoin(code, loud: true)
            joinRetryInterval = 15
            publish()
            let name = code.inviter.name.isEmpty ? "the inviter" : code.inviter.name
            emit(.message("Asked \(name) to let you into \(code.groupName). It shows under Channels until you're in."))
        }
    }

    private var pendingJoinCodes: [GroupJoinCode] {
        state.pendingJoins.compactMap { try? GroupJoinCode(encoded: $0) }
    }

    private var lastJoinRetry = Date.distantPast
    /// 15 s, doubling to 10 min: the owner may be away, or may have said no (we aren't told).
    private var joinRetryInterval: TimeInterval = 15

    /// Sends (again) the request to join `code`'s group, freshly sealed. Loud also pushes it to
    /// the inviter's phone as a notification and leaves it in the relay; otherwise only their
    /// last known addresses (cheap, for retries).
    private func sendJoin(_ code: GroupJoinCode, loud: Bool) {
        guard let inviter = contact(id: code.inviter.id), let mine = try? myCard(for: inviter),
              let packet = try? GroupJoin.seal(card: mine, for: code, timestamp: currentTimestamp(),
                                               builder: builder) else { return }
        guard loud else {
            sendAnyway(packet, to: inviter)
            return
        }
        deliverAnyway(packet, to: inviter)
        guard let wire = shield(packet) else { return }
        apns?.sendJoinRequest(wire, to: inviter) { [weak self] failure in
            guard let failure else { return }
            self?.log.notice("Join request push failed: \(failure, privacy: .public)")
        }
    }

    /// Drops joins that finished or expired, and re-sends the rest.
    private func retryJoins(loud: Bool) {
        lastJoinRetry = Date()
        joinRetryInterval = min(joinRetryInterval * 2, 600)
        let pending = pendingJoinCodes.filter { !$0.isExpired && channel($0.groupID) == nil }
        if pending.count != state.pendingJoins.count {
            state.pendingJoins = pending.map(\.encoded)
            save()
            publish()
        }
        guard !pending.isEmpty else { return }
        for code in pending { sendJoin(code, loud: loud) }
        fetchRelay()   // the group key may be waiting there
    }

    /// "Ask again": pushes the request to the inviter's phone once more.
    func retryJoin(_ groupID: ChannelID) {
        queue.async { [self] in
            guard let code = pendingJoinCodes.first(where: { $0.groupID == groupID }) else { return }
            sendJoin(code, loud: true)
            emit(.message("Asked \(code.inviter.name.isEmpty ? "the inviter" : code.inviter.name) again"))
        }
    }

    func cancelJoin(_ groupID: ChannelID) {
        queue.async { [self] in
            state.pendingJoins = pendingJoinCodes.filter { $0.groupID != groupID }.map(\.encoded)
            save()
            publish()
        }
    }

    /// Someone scanned one of our codes: add them, then send the group key to them and the
    /// updated member list to everyone (GROUP_INVITE, sealed to each member).
    private func handleGroupJoin(_ packet: Data, relayed: Bool) {
        guard let opened = GroupJoin.open(packet, codes: liveJoinCodes, maxAge: relayed ? Relay.lifetime : 600),
              let group = channel(opened.code.groupID), group.kind == .group else { return }
        let card = opened.join.card
        guard card.id != identity.id, !isBlocked(card.id) else { return }
        let key = group.id.bytes + card.id.bytes
        if group.members.contains(card.id) {
            // Already let in; the key hasn't reached them yet: send it to them again, but at most
            // once a minute (their phone retries, and a copied request could be replayed).
            if let last = lastReinvite[key], Date().timeIntervalSince(last) < 60 { return }
            lastReinvite[key] = Date()
            addContact(card, announce: false)
            if let contact = self.contact(id: card.id) { sendInvite(group, to: contact) }
            return
        }
        guard !state.deniedJoins.contains(key) else { return }
        // Ask first. Their phone repeats the request until let in, so a newer card replaces this one.
        // Capped, and forgotten after a while: anyone with a photo of the code could send many.
        let now = Date()
        heldJoins.removeAll { $0.key == key || now.timeIntervalSince($0.received) > PTTEngine.heldJoinLifetime }
        guard heldJoins.count < PTTEngine.maxHeldJoins else { return }
        heldJoins.append((key, group.id, card, now))
        publish()
    }

    /// Join requests waiting for a yes or no.
    private var heldJoins: [(key: Data, groupID: ChannelID, card: ContactCard, received: Date)] = []
    private static let maxHeldJoins = 10
    private static let heldJoinLifetime: TimeInterval = 15 * 60
    private var lastReinvite: [Data: Date] = [:]

    /// Let them in, or not. No is remembered, so their retries don't ask again.
    func answerJoinRequest(_ id: Data, allow: Bool) {
        queue.async { [self] in
            guard let held = heldJoins.first(where: { $0.key == id }) else { return }
            heldJoins.removeAll { $0.key == id }
            if allow {
                admit(held.card, to: held.groupID)
            } else {
                state.deniedJoins = Array((state.deniedJoins + [id]).suffix(100))
                save()
            }
            publish()
        }
    }

    /// Adds them as a contact and group member, and sends the group key to everyone, them included.
    private func admit(_ card: ContactCard, to groupID: ChannelID) {
        guard !isBlocked(card.id) else { return }
        addContact(card)
        guard let i = channelIndex[groupID] else { return }
        let isNew = !state.channels[i].members.contains(card.id)
        if isNew {
            state.channels[i].members.append(card.id)
            save()
        }
        if readmit(card.id, at: i) {
            emit(.message("\(card.name.isEmpty ? "Someone" : card.name) joined \(state.channels[i].name)"))
            return
        }
        let group = state.channels[i]
        for member in group.members {
            if let contact = self.contact(id: member) { sendInvite(group, to: contact) }
        }
        if isNew { emit(.message("\(card.name.isEmpty ? "Someone" : card.name) joined \(group.name)")) }
    }

    /// Someone removed earlier is being added back: drop the removal and rekey, so the invite
    /// that lists them is newer than the removal everyone remembers. True if it rekeyed (which
    /// sends the invites).
    private func readmit(_ id: IdentityID, at i: Int) -> Bool {
        guard state.channels[i].removed?.contains(where: { $0.member == id }) == true else { return false }
        state.channels[i].removed?.removeAll { $0.member == id }
        rekeyGroup(at: i)
        return true
    }

    /// How far ahead of ours a group rekey may be: a member offline for a few rekeys still
    /// catches up, but no one can jump the epoch so far that later rekeys stop counting.
    static let maxGroupEpochJump = 16

    private func acceptInvite(_ invite: GroupInvite, from sender: SenderID) {
        let memberIDs = invite.memberCards.map(\.id)
        guard memberIDs.contains(identity.id), let inviter = self.contact(sender), memberIDs.contains(inviter.id) else {
            return
        }
        let id = invite.keys.channelID
        if channelIndex[id] == nil, state.leftGroups.contains(id) {
            refuseLeftGroup(id, from: inviter)
            return
        }
        if let i = channelIndex[id] {
            // Only a member of an existing group may change it, and never a private channel:
            // otherwise a contact could swap in their own key for our channel with someone else.
            let existing = state.channels[i]
            guard existing.kind == .group, existing.members.contains(inviter.id) else {
                log.notice("Refused a group invite for a channel the sender can't change")
                return
            }
            updateGroup(at: i, with: invite, from: inviter)
            return
        } else {
            // A new group's ID must not be one a private channel with any of its members would use.
            for card in invite.memberCards where card.id != identity.id {
                if let direct = try? Channel.direct(local: identity, peer: card), direct.id == id { return }
            }
        }
        for card in invite.memberCards where card.id != identity.id {
            addContact(card, announce: false, forwarded: card.id != inviter.id)
        }
        let removedIDs = Set(invite.removed.map(\.member))
        let others = memberIDs.filter { $0 != identity.id && !removedIDs.contains($0) && !isBlocked($0) }
        // The inviter sealed this key to everyone it lists, so a blocked person on the list holds
        // it: they're recorded as removed, and the key is replaced (below) before it's used.
        let blockedListed = memberIDs.filter { $0 != identity.id && isBlocked($0) && !removedIDs.contains($0) }
        var group = Channel(kind: .group, name: invite.name, keys: invite.keys, members: others)
        group.removed = Array((invite.removed.filter { $0.member != identity.id }
                               + blockedListed.map { GroupRemoval(member: $0, epoch: invite.keys.epoch &+ 1) })
                              .suffix(GroupRemoval.maxKept))
        group.keyAuthor = inviter.id
        state.channels.append(group)
        if state.pendingJoins.contains(where: { (try? GroupJoinCode(encoded: $0))?.groupID == invite.keys.channelID }) {
            // The group we asked to join: select it.
            state.pendingJoins.removeAll { (try? GroupJoinCode(encoded: $0))?.groupID == invite.keys.channelID }
            state.settings.selectedChannel = invite.keys.channelID
        }
        save()
        if !blockedListed.isEmpty, let i = channelIndex[group.id] { rekeyGroup(at: i) }
        publish()
        emit(.joinedGroup(invite.name))
    }

    /// An invite for a group we're in, from a member: a rekey, a new member, a rename, or a copy
    /// of what we have. Removals from it and ours both stand; if a removed member still holds
    /// the key we end up with, we replace it.
    private func updateGroup(at i: Int, with invite: GroupInvite, from inviter: Contact) {
        let existing = state.channels[i]
        let invited = Set(invite.memberCards.map(\.id))
        let gap = Int(invite.keys.epoch) - Int(existing.keys.epoch)
        let adopt: Bool
        if gap > 0 {
            adopt = gap <= PTTEngine.maxGroupEpochJump
            if !adopt { log.notice("Refused a group rekey too far ahead (\(gap) epochs)") }
        } else if gap == 0, invite.keys != existing.keys {
            // Two members rekeyed at once: everyone keeps the same one of the two keys.
            adopt = invite.keys.key.lexicographicallyPrecedes(existing.keys.key)
        } else {
            adopt = false
        }

        // A rekey's member list is the whole truth; an invite for the same epoch adds members.
        // An older one adds nobody (it could bring back someone removed since).
        var members: Set<IdentityID>
        if gap > 0 {
            members = adopt ? invited : Set(existing.members)
        } else if gap == 0 {
            members = Set(existing.members).union(invited)
        } else {
            members = Set(existing.members)
        }
        members.remove(identity.id)
        // Someone we blocked is never in our copy of the group: nothing we send is sealed to them.
        members = members.filter { !isBlocked($0) }

        // Removals: ours and theirs. One is lifted only by a newer key we take, sent by someone
        // other than the removed member, that lists them again (they were added back).
        var removals = existing.removed ?? []
        for r in invite.removed where r.member != identity.id && !removals.contains(r) { removals.append(r) }
        if adopt {
            removals.removeAll { invited.contains($0.member) && invite.keys.epoch > $0.epoch && inviter.id != $0.member
                                 && !isBlocked($0.member) }
        }
        // Someone we blocked stays removed whoever lists them: a record at the epoch after the
        // key we keep, so the rekey below leaves them out for everyone (and says why).
        for b in invited where b != identity.id && isBlocked(b) && !removals.contains(where: { $0.member == b }) {
            removals.append(GroupRemoval(member: b, epoch: (adopt ? invite.keys.epoch : existing.keys.epoch) &+ 1))
        }
        let removedIDs = Set(removals.map(\.member))
        let droppedNow = Set(existing.members).intersection(removedIDs)
        members.subtract(removedIDs)
        // New members we don't know yet become contacts (only from an invite we go along with).
        if adopt || gap == 0 {
            for card in invite.memberCards where card.id != identity.id && members.contains(card.id) {
                addContact(card, announce: false, forwarded: card.id != inviter.id)
            }
        }

        // Who holds the key we keep: if any of them is removed, or a member we keep doesn't
        // have it (a same-epoch race lost their invite), a new key goes to everyone left.
        let holders = adopt ? invited : Set(existing.members).union([identity.id])
        let mustRekey = !holders.isDisjoint(with: removedIDs) || !droppedNow.isEmpty
            || (adopt && gap == 0 && !members.isSubset(of: invited))
            // The inviter handed our key (same epoch) to someone we blocked.
            || (gap == 0 && invited.contains { isBlocked($0) })

        if adopt {
            state.channels[i].previousKeys = existing.keys
            state.channels[i].keys = invite.keys
            state.channels[i].keyAuthor = inviter.id
        }
        state.channels[i].members = Array(members).sorted()
        state.channels[i].removed = Array(removals.suffix(GroupRemoval.maxKept))
        // A member renamed the group (only from an invite we go along with).
        if adopt || gap == 0, !invite.name.isEmpty, invite.name != existing.name {
            state.channels[i].name = invite.name
            if state.settings.selectedChannel == existing.id { ptt.setDescriptorName(invite.name) }
        }
        save()
        publish()
        if mustRekey { rekeyGroup(at: i) }
    }

    // MARK: - Settings and selection

    func select(_ channel: ChannelID) {
        queue.async { [self] in
            state.settings.selectedChannel = channel
            ptt.setDescriptorName(self.channel(channel)?.name ?? "NXTPTT")
            save()
            if let selected = self.channel(channel) { warmUp(selected) }
        }
    }

    /// Reaches out to everyone on a channel we may be about to talk on, so the first press goes
    /// straight to them instead of waiting on a wake or the relay: a HELLO to their last known
    /// addresses, and the same HELLO in a silent push, which wakes their app briefly in the
    /// background to punch back (PROTOCOL.md §8.2). At most every 45 s per contact.
    private var lastWarmUp: [SenderID: Date] = [:]

    private func warmUp(_ channel: Channel) {
        guard !state.watchPrimary else { return }
        for member in channel.members.prefix(16) {
            guard let contact = self.contact(id: member), !isLinked(contact.senderID),
                  Date().timeIntervalSince(lastWarmUp[contact.senderID] ?? .distantPast) > 45 else { continue }
            lastWarmUp[contact.senderID] = Date()
            sendHello(to: contact, replyRequested: true, endpoints: [], candidates: contact.reachability.candidates)
            // Not to someone on Do Not Disturb: their phone stays undisturbed until we talk.
            if let quiet = state.peerQuiet.first(where: { $0.id == contact.id }), !quiet.breaksThrough { continue }
            if let apns, let direct = directChannel(for: contact.id),
               let packet = helloPacket(replyRequested: true, keys: direct.keys, to: contact),
               let wire = shield(packet) {
                apns.sendBackground(wire, to: contact)
            }
        }
    }

    func setMonitored(_ channel: ChannelID, _ monitored: Bool) {
        queue.async { [self] in
            guard let i = channelIndex[channel] else { return }
            state.channels[i].isMonitored = monitored
            save()
        }
    }

    func updateSettings(_ change: @escaping (inout Settings) -> Void) {
        queue.async { [self] in
            let before = state.settings
            change(&state.settings)
            save()
            applyTransportSettings()
            if before.displayName != state.settings.displayName || before.nameConfirmed != state.settings.nameConfirmed {
                if state.settings.nameConfirmed, !state.settings.displayName.isEmpty {
                    NameKeychain.save(state.settings.displayName)
                }
                announceReachability()
            }
        }
    }

    func setDeviceToken(_ token: Data) {
        queue.async { [self] in
            guard state.deviceToken != token else { return }
            state.deviceToken = token
            save()
            announceReachability()
        }
    }

    /// Installs a push key shared by a friend (an `nxtptt://pushkey/` link). Throws if invalid.
    func installPushKey(uri: String) throws {
        let key = try PushKey(uri: uri)
        queue.async { [self] in
            PushKeyKeychain.save(key)
            cachedPushKey = nil
            if !bundlesPushKey { apns = APNsClient.fromKeychain() }
            publish()
            syncWatch()
        }
    }

    /// A link that gives another device this device's push key. Share only with people you trust.
    func pushKeyURI() -> String? {
        queue.sync { PushKeyKeychain.load()?.uri }
    }

    func injectWatchAudio(_ pcm: Data) {
        queue.async { [self] in audio.injectCapturedPCM(pcm, sampleRate: 16_000) }
    }

    /// The signed card other people scan to add us.
    func myCardURI(completion: @escaping (String?) -> Void) {
        queue.async { [self] in
            let uri = try? myCard().uri
            DispatchQueue.main.async { completion(uri) }
        }
    }

    func safetyNumber(with contactID: IdentityID) -> String? {
        queue.sync { contact(id: contactID).map { SafetyNumber.compute(identity.publicIdentity, $0.identity) } }
    }

    private func applyTransportSettings() {
        ToneSynth.chirpFrequency = state.settings.deepChirp ? ToneSynth.deepChirpHz : ToneSynth.classicChirpHz
        transport.stunEnabled = state.settings.stunEnabled
        transport.staticCandidates = state.settings.parsedStaticCandidates
    }

    // MARK: - Sending

    private var myReachability: Reachability { myReachability(for: nil) }

    /// What we tell `contact` about reaching us. Their relay inbox is theirs alone (§11.1);
    /// with no contact (links, QR codes, group codes) it's the public one.
    private func myReachability(for contact: Contact?) -> Reachability {
        let env = APNsClient.environment(of: .main)
        let mailbox = relay != nil && state.settings.relayEnabled ? state.relayMailbox : nil
        return Reachability(apnsPTTToken: state.pttToken, apnsDeviceToken: state.deviceToken, apnsEnvironment: env,
                            apnsTopic: Bundle.main.bundleIdentifier, candidates: transport.localCandidates,
                            prekey: prekeys.signed,
                            relayMailbox: mailbox.map { m in contact.map { Relay.pairMailbox(master: m, peer: $0.id) } ?? m },
                            apnsWatchToken: state.settings.standaloneWatch ? state.watchToken : nil)
    }

    /// Every relay tag we receive under: the public inbox and each contact's.
    private func inboxTags(at date: Date = Date()) -> [String] {
        guard let mailbox = state.relayMailbox else { return [] }
        return Relay.inboxTags(master: mailbox, peers: state.contacts.map(\.id), at: date)
    }

    // MARK: - One-time pad: keeping it (docs/PADLINK.md §5, §6)

    /// Opened pad texts, oldest first, until dismissed. Memory only.
    private var padMessages: [PadMessage] = []

    private func padRecord(_ id: IdentityID) -> PadRecord? { state.pads.first { $0.id == id } }

    /// §7.3: this contact's link is held to the pad. Kept with the contact until the pad is
    /// removed, also when the pad file itself is lost.
    private func isEstablished(_ id: IdentityID) -> Bool { padRecord(id)?.established ?? false }

    /// Changes the contact's pad record, making it first if there is none. The caller saves.
    private func updatePadRecord(_ id: IdentityID, _ change: (inout PadRecord) -> Void) {
        if let r = state.pads.firstIndex(where: { $0.id == id }) {
            change(&state.pads[r])
        } else {
            var record = PadRecord(id: id)
            change(&record)
            state.pads.append(record)
        }
    }

    /// The pairing screen is about to exchange pad with this contact: where the exchange
    /// starts. Nil when it must not run: the contact is unknown or blocked, or their pad file
    /// is there but cannot be read (it is never written over), or pads cannot be made in this
    /// run, or every block index has been used.
    func padBegin(with id: IdentityID, completion: @escaping (PadExchangeStart?) -> Void) {
        queue.async { [self] in
            var start: PadExchangeStart?
            defer {
                let answer = start
                DispatchQueue.main.async { completion(answer) }
            }
            guard contact(id: id) != nil, !isBlocked(id), !vault.isUnavailable(id) else { return }
            if let book = vault.book(for: id) {
                // The round is the smallest even index above every block this pad ever held;
                // the floor is the lowest block still held (the round itself if none is).
                guard let round = book.nextRound else { return }
                start = PadExchangeStart(startRound: round, floor: book.lowestIndex ?? round)
            } else if vault.newBook(local: identity.id, peer: id) != nil {
                start = PadExchangeStart(startRound: 0, floor: 0)
            }
        }
    }

    /// Stores a block the two phones just made. True only when the block is in the pad file
    /// on disk; the pairing screen shows its digest to the other phone after that and not
    /// before (§5.2 rule 5). An index is never written twice. If the write fails the pad in
    /// memory is as it was, and the block does not exist.
    func padStore(block index: UInt16, bytes: Data, with id: IdentityID, completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            var stored = false
            defer {
                let answer = stored
                DispatchQueue.main.async { completion(answer) }
            }
            guard contact(id: id) != nil, !isBlocked(id), !vault.isUnavailable(id) else { return }
            let isNew = vault.book(for: id) == nil
            guard var book = vault.book(for: id) ?? vault.newBook(local: identity.id, peer: id) else { return }
            if isNew {
                // A new pad numbers its blocks from 0 again. If the session's stored answer names
                // a link cell, that was a cell of an earlier pad (removed, or lost): noted, on
                // disk, before the new pad exists, so that the tidy-up of §6.3 never spends the
                // new pad's cell of the same name for it. (See `PadRecord.answeredBefore`.)
                let answered = directChannel(for: id)?.session?.answeredOfferID
                updatePadRecord(id) { $0.answeredBefore = answered }
                guard saveNow() else { return }
            }
            guard book.store(block: index, bytes: bytes), vault.commit(book, for: id) else { return }
            stored = true
            if isNew || padRecord(id)?.hasPad != true {
                // The first block: from here on, a missing pad file means the pad was lost.
                updatePadRecord(id) { record in
                    record.hasPad = true
                    record.made = isNew ? Date() : (record.made ?? Date())
                    record.peerHoldsPad = false
                }
                _ = saveNow()
            } else {
                publish()
            }
        }
    }

    /// The other phone showed a digest of its stored block equal to ours: this phone may send
    /// with its half of the block (§5.3). If the write is lost the block only receives.
    func padMarkSendUsable(block index: UInt16, with id: IdentityID) {
        queue.async { [self] in
            guard var book = vault.book(for: id), book.markSendUsable(index), vault.commit(book, for: id) else { return }
            publish()
        }
    }

    /// The other phone showed a different digest: this phone never sends with the block.
    func padMarkDead(block index: UInt16, with id: IdentityID) {
        queue.async { [self] in
            guard var book = vault.book(for: id), book.markDead(index), vault.commit(book, for: id) else { return }
            publish()
        }
    }

    /// The other phone no longer holds any block below `floor` (it lost its pad and started
    /// again): ours below it are deleted, since nothing made with them could be opened (§5.2
    /// rule 6).
    func padDrop(below floor: UInt16, with id: IdentityID) {
        queue.async { [self] in
            guard var book = vault.book(for: id), book.dropBlocks(below: floor) > 0, vault.commit(book, for: id) else { return }
            // A link cell reserved for a pending offer may have gone with its block: that offer
            // can never complete, and is dropped (§6.3).
            reconcilePad(id)
            publish()
        }
    }

    /// The pairing screen is done with this contact (the phones parted, or it closed).
    func padExchangeEnded(with id: IdentityID) {
        queue.async { [self] in
            guard let contact = contact(id: id) else { return }
            // §7.3: established once this phone holds four link cells it can still take.
            if let book = vault.book(for: id), book.canEstablish { establish(id) }
            guard isEstablished(id) else {
                publish()
                return
            }
            // A pairing lets a first mix that was given up be tried again (§7.2).
            updatePadRecord(id) { $0.mixTried = false }
            // On disk before the first pad offer can go out: a relaunch must not find this
            // link free of the pad again.
            _ = saveNow()
            startFirstMix(with: contact)
        }
    }

    /// Takes an opened pad text off the screen. It was in memory only, so it is gone.
    func dismissPadMessage(_ id: String) {
        queue.async { [self] in
            padMessages.removeAll { $0.id == id }
            publish()
        }
    }

    /// Contact page › Remove one-time pad (§6.5): the pad file is deleted, and "has a pad" and
    /// "established" are cleared on this phone. The session keeps running as it is.
    ///
    /// The other phone is not told (§9). It still holds its pad and stays established: it
    /// refuses a restart of ours that comes without the pad and counts it for its contact
    /// page, and its own pad offers reach us with fields we can no longer check, which is
    /// how this phone learns that "their phone still holds a one-time pad for this link".
    /// Ordinary rekeys of a link that is already pad-seeded keep working. Once the link needs
    /// a restart it stops, until the two pair again in person or the pad is removed there too.
    func removePad(with id: IdentityID) {
        queue.async { [self] in
            // A file that cannot be deleted leaves everything as it is: the link stays held
            // to the pad rather than coming off it with pad bytes still on the phone.
            guard vault.delete(for: id) else {
                emit(.message("The one-time pad couldn't be removed. Try again."))
                return
            }
            state.pads.removeAll { $0.id == id }
            padUntidy.remove(id)
            padOfferOnDisk[id] = nil
            lastRefusedRestart[id] = nil
            save()
            // A pending offer of ours that was made with the pad can never complete now: dropped.
            reconcilePad(id)
        }
    }

    /// What the screens may know about each contact's pad.
    private func padStatuses() -> [IdentityID: PadStatus] {
        var statuses: [IdentityID: PadStatus] = [:]
        for contact in state.contacts {
            let record = padRecord(contact.id), book = vault.book(for: contact.id)
            // (A record that holds nothing to show, only bookkeeping, is no pad.)
            let flagged = record.map { $0.hasPad || $0.established || $0.peerHoldsPad || $0.refusedRestarts > 0 } ?? false
            guard flagged || book != nil || vault.isUnavailable(contact.id) else { continue }
            let counts = book?.counts ?? PadCounts()
            var status = PadStatus()
            status.hasPad = counts.blocks > 0
            // Flagged, and nothing readable here: lost. (A file that cannot be read in this
            // run counts: it is not used either.)
            status.lost = !status.hasPad && ((record?.hasPad ?? false) || vault.isUnavailable(contact.id))
            status.established = record?.established ?? false
            // (Not while a pad write that the new keys wait for has failed: the engine holds the
            // link back then, and the screen must not call it secured.)
            status.seeded = !padUntidy.contains(contact.id)
                && (directChannel(for: contact.id)?.session?.isPadSeeded ?? false)
            status.blocks = counts.blocks
            status.restartsLeft = counts.freshLinkCells
            status.messagesLeft = counts.freshTextCells
            status.refusedRestarts = record?.refusedRestarts ?? 0
            status.refusedAt = record?.refusedAt
            status.peerHoldsPad = !status.hasPad && (record?.peerHoldsPad ?? false)
            status.made = record?.made
            statuses[contact.id] = status
        }
        return statuses
    }

    // MARK: - One-time pad: sealed text (docs/PADLINK.md §8)

    /// Seals `text` with a text cell of the contact's one-time pad and sends it as the text of
    /// a call alert, or does neither. There is no other way for this text to go: if the pad
    /// cannot seal it or the link cannot carry it, nothing is sent and the result says why.
    /// The completion is called on the main thread.
    func sendPadText(_ text: String, to id: IdentityID, completion: @escaping (PadSendResult) -> Void) {
        queue.async { [self] in
            let result = sealAndSendPadText(text, to: id)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func sealAndSendPadText(_ text: String, to id: IdentityID) -> PadSendResult {
        // Everything that can stop it is asked BEFORE any pad is spent: nothing down to
        // `sealText` changes anything on this phone.
        let length = text.utf8.count
        guard length > 0 else { return .empty }
        guard length <= PadGeometry.maxTextBytes else { return .tooLong }   // never cut short
        guard let contact = contact(id: id), let i = contactsBySender[contact.senderID],
              let channel = directChannel(for: id), let session = channel.session else { return .failed }
        guard var book = vault.book(for: id), book.counts.freshTextCells > 0 else { return .noCells }
        // The link has to be able to carry it: a post-quantum epoch to send under (they drop a
        // call alert under epoch 0), pad-seeded if the pad is established (§7.3 rule 2), and a
        // key of theirs to seal the protocol-2 envelope to (a one-time key that is still good,
        // else their signed prekey: what `sealTarget` will take).
        var probe = contact
        guard session.isQuantumSafe, session.sendEpoch >= 1, channel.keys.epoch >= 1, !padHolds(id),
              contact.reachability.prekey != nil || probe.takeOneTimeKey() != nil else {
            rekeyIfDue(contact)
            return .linkNotReady
        }
        // And there has to be a way to them: the live link, a push, or their relay mailbox.
        guard isLinked(contact.senderID)
                || (apns != nil && contact.reachability.apnsDeviceToken != nil)
                || (relay != nil && state.settings.relayEnabled && contact.reachability.relayMailbox != nil) else {
            return .noRoute
        }

        // The message ID and the send time are fixed here: the pad's tag covers both, and the
        // packet below carries exactly these.
        let messageID = MessageID.random(), timestamp = currentTimestamp()
        let padText: Data
        do {
            padText = try book.sealText(text, channelID: channel.id, senderID: identity.id, messageID: messageID,
                                        timestamp: timestamp)
        } catch PadError.emptyText {
            return .empty
        } catch PadError.textTooLong {
            return .tooLong
        } catch PadError.noFreshTextCell {
            return .noCells
        } catch {
            return .failed
        }
        // PAD FILE: the cell is spent on disk before anything made with it exists outside this
        // function. If that fails, what was sealed is thrown away here and nothing is sent.
        guard vault.commit(book, for: id) else { return .failed }

        // Inside protocol 2, not instead of it: the same envelope as a typed text, sealed to
        // one of their keys, with the pad text in place of the text. Built once.
        let alert = CallAlert(name: state.settings.displayName, timestamp: timestamp, padText: padText)
        guard let target = sealTarget(forContactAt: i),
              let plaintext = try? alert.encoded(sealingTextFor: target, channelID: channel.id, messageID: messageID),
              let packet = try? builder.seal(.callAlert, plaintext: plaintext, keys: channel.keys, messageID: messageID) else {
            save()
            return .failed   // the cell is gone; the text was not sent, and is not sent another way
        }
        save()   // one of their one-time keys was used up
        // The one packet, down whichever path reaches them; only the shield differs per copy.
        deliverCallAlert(packet, to: contact, what: "One-time-pad message")
        return .sent
    }

    /// Messages (sender and message ID) already opened, or found unopenable, in this run: a
    /// later copy of one is dropped without a word.
    private var padSeen: [String] = []

    private func notePadSeen(_ key: String) {
        padSeen.append(key)
        if padSeen.count > 200 { padSeen.removeFirst(padSeen.count - 200) }
    }

    /// A CALL_ALERT whose text is sealed with the pad (PADLINK.md §8, Delivery). On screen it
    /// is opened now. In every other case (the app in the background, Do Not Disturb, the
    /// Apple Watch in charge) its inner envelope is kept for when the app comes to the screen,
    /// and it is announced in fixed words.
    private func receivePadText(_ padText: Data, alert: CallAlert, inbound: InboundPacket, relayed: Bool) {
        let sender = inbound.header.senderID
        guard inbound.channel.kind == .direct, let contact = contact(sender) else { return }
        let envelope = RelayInbox.PadEnvelope(channelID: inbound.channel.id.bytes, sender: contact.id.bytes,
                                              messageID: inbound.header.messageID.bytes, timestamp: alert.timestamp,
                                              padText: padText, received: Date(), slow: relayed)
        guard !padSeen.contains(envelope.key) else { return }
        let quiet = holds(sender)
        if isForeground, !quiet, !state.watchPrimary, openPadEnvelope(envelope, live: true) == .done { return }
        // Kept. (Also one that could not be dealt with just now: the pad file would not take
        // the write, or cannot be read in this run.) A second copy is not announced again.
        guard RelayInbox.keepPadEnvelope(envelope) else { return }
        diskCache = nil
        if quiet { emit(.message("One-time-pad message from \(contact.name) · held by Do Not Disturb")) }
        let name = contact.name
        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState != .active else { return }
            let content = UNMutableNotificationContent()
            content.title = quiet ? "Call alert · Do Not Disturb" : "Call alert"
            content.body = RelayInbox.padNotice(from: name)   // fixed words, never the text
            content.threadIdentifier = "call-alert"
            if !quiet { content.sound = .default }
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        publish()
    }

    private enum PadOpening {
        /// Dealt with: shown, shown as unopenable, or dropped. The envelope is not needed again.
        case done
        /// Not now (the pad file cannot be read in this run, or would not take the write): the
        /// envelope is kept, and nothing has changed.
        case later
    }

    /// Opens one pad-sealed text (PADLINK.md §8, Receiver). `live`: it arrived just now, with
    /// the app on screen, and gets the call alert's sound.
    ///
    ///   - The tag verifies and the text is well-formed: the cell is spent, the pad file is
    ///     written, and only then is the text put on screen, labelled as a one-time-pad
    ///     message because of that check and nothing else.
    ///   - The cell was already spent here: a second copy. Dropped without a word.
    ///   - Anything else, no pad at all included: shown as a one-time-pad message that could
    ///     not be opened, so that two phones whose pads have drifted apart find out.
    private func openPadEnvelope(_ envelope: RelayInbox.PadEnvelope, live: Bool) -> PadOpening {
        guard let channelID = try? ChannelID(bytes: envelope.channelID),
              let senderID = try? IdentityID(bytes: envelope.sender),
              let messageID = try? MessageID(bytes: envelope.messageID),
              let contact = contact(id: senderID), directChannel(for: senderID)?.id == channelID else {
            return .done   // from nobody this phone knows (any more)
        }
        if padSeen.contains(envelope.key) { return .done }
        if vault.isUnavailable(senderID) { return .later }
        var text: String?
        if var book = vault.book(for: senderID) {
            switch book.openText(envelope.padText, channelID: channelID, senderID: senderID, messageID: messageID,
                                 timestamp: envelope.timestamp) {
            case .duplicate:
                notePadSeen(envelope.key)
                return .done
            case .opened(let opened):
                // The cell is spent (zeroed) on disk before the text is shown: after a crash the
                // same message must not open a second time.
                guard vault.commit(book, for: senderID) else { return .later }
                // The call alert's age limit, applied to the send time now that the pad has
                // authenticated it: the limit it arrived under, measured when it arrived. Too old
                // (or from the future): not shown as opened. The cell stays spent.
                let age = envelope.received.timeIntervalSince1970 - Double(envelope.timestamp) / 1000
                let limit = envelope.slow ? Relay.lifetime : ReplayGuard.maxClockSkew
                if age <= max(limit, ReplayGuard.maxClockSkew), -age <= ReplayGuard.maxClockSkew { text = opened }
            case .failed:
                break
            }
        }
        notePadSeen(envelope.key)
        padMessages.append(PadMessage(id: messageID.bytes.hex, from: senderID, name: contact.name, text: text,
                                      sent: Date(timeIntervalSince1970: Double(envelope.timestamp) / 1000)))
        if padMessages.count > 50 { padMessages.removeFirst(padMessages.count - 50) }
        if live {
            // The page's own sound. If a notification is posted too (the app is just leaving
            // the screen), it has the fixed words.
            audioOrNotify(.callAlert, title: "Call alert", body: RelayInbox.padNotice(from: contact.name))
        }
        publish()
        return .done
    }

    /// Opens the pad-sealed texts that were kept (by the notification extension, or by this
    /// app while it was not on screen), now that it is. `cameToScreen`: the app has just come
    /// to the screen, and every kept text is opened, one from a contact held by Do Not
    /// Disturb included (reading is no disturbance; it makes no sound). Otherwise those wait.
    private func openKeptPadTexts(cameToScreen: Bool) {
        guard isForeground, !state.watchPrimary else { return }
        let kept = RelayInbox.padEnvelopes()
        guard !kept.isEmpty else { return }
        var done: Set<String> = []
        for envelope in kept {
            if !cameToScreen, let sender = try? IdentityID(bytes: envelope.sender), holds(sender.senderID) { continue }
            if openPadEnvelope(envelope, live: false) == .done { done.insert(envelope.key) }
        }
        guard !done.isEmpty else { return }
        // Taken out of the file as it is now: one added meanwhile stays.
        RelayInbox.removePadEnvelopes(done)
        diskCache = nil
        publish()
    }

    // MARK: - Face-to-face pairing

    /// Our signed card for Orbit face-to-face pairing: keys, name, push tokens, addresses, relay
    /// mailbox and current signed prekey, so the other phone can reach us directly and
    /// forward-secret from the start.
    func faceCard(completion: @escaping (ContactCard?) -> Void) {
        queue.async { [self] in
            _ = rotatePrekeysIfNeeded()
            let card = try? myCard()
            DispatchQueue.main.async { completion(card) }
        }
    }

    /// Adds a contact whose signed card was read face to face, and says hello straight to the
    /// addresses it lists. They hold our card already, so nothing waits on the relay. Not yet
    /// verified: another screen in view could have been read first (`faceVerified` marks it once
    /// both phones confirmed the exchange).
    func addFacePaired(_ card: ContactCard) {
        queue.async { [self] in
            if isBlocked(card.id) {
                emit(.message("\(card.name.isEmpty ? "This person" : card.name) is blocked. Unblock them in Settings › Blocked people first."))
                return
            }
            addContact(card)
        }
    }

    /// The face-to-face handshake completed both ways with this card.
    func faceVerified(_ id: IdentityID) {
        queue.async { [self] in markVerified(id) }
    }

    /// Confirmed in person (optical handshake) or by comparing safety numbers.
    func setVerified(_ id: IdentityID, _ verified: Bool) {
        queue.async { [self] in
            guard let i = state.contacts.firstIndex(where: { $0.id == id }) else { return }
            state.contacts[i].verifiedAt = verified ? Date() : nil
            save()
        }
    }

    private func markVerified(_ id: IdentityID) {
        guard let i = state.contacts.firstIndex(where: { $0.id == id }), !state.contacts[i].isVerified else { return }
        state.contacts[i].verifiedAt = Date()
        save()
    }

    /// What this phone shows over light: public keys, name and relay mailbox.
    func lightProfile(completion: @escaping (Data?) -> Void) {
        queue.async { [self] in
            let profile = state.relayMailbox.map {
                LightProfile(identity: identity.publicIdentity, name: state.settings.displayName, relayMailbox: $0).encoded
            }
            DispatchQueue.main.async { completion(profile) }
        }
    }

    /// Adds a contact read over light, then sends them our full signed card through every path we
    /// have (the relay mailbox they just showed us, above all). Their card comes back the same way.
    func addLightPaired(_ profile: LightProfile) {
        queue.async { [self] in
            guard profile.identity.id != identity.id else { return }
            if contact(id: profile.identity.id) == nil {
                // The light carries no name; their signed card fills it in when it arrives.
                let name = profile.name.isEmpty ? "New contact" : profile.name
                state.contacts.append(Contact(identity: profile.identity, name: name,
                                              relayMailbox: profile.relayMailbox))
                if let direct = try? Channel.direct(local: identity, peer: profile.identity, name: name) {
                    state.channels.append(direct)
                    if state.settings.selectedChannel == nil { state.settings.selectedChannel = direct.id }
                }
                save()
            }
            markVerified(profile.identity.id)   // their keys came over light, phone to phone
            guard let contact = self.contact(id: profile.identity.id) else { return }
            sendCard(to: contact)
        }
    }

    private func sendCard(to contact: Contact) {
        guard !padKeysHeldBack(contact.id),
              let direct = directChannel(for: contact.id), let card = try? myCard(for: contact),
              let packet = try? builder.seal(.card, plaintext: card.encoded, keys: direct.keys) else { return }
        deliverAnyway(packet, to: contact)
    }

    /// Control messages that must arrive even if they're offline: live link or last known
    /// addresses, and their relay mailbox.
    private func deliverAnyway(_ packet: Data, to contact: Contact) {
        sendAnyway(packet, to: contact)
        guard let relay, state.settings.relayEnabled, let mailbox = contact.reachability.relayMailbox,
              let payload = Relay.encode(packets: shieldAll([packet])) else { return }
        Task { [weak self] in
            if let name = try? await relay.upload(payload: payload, tag: Relay.tag(mailbox: mailbox)) {
                self?.queue.async {
                    self?.state.relayUploads[name] = Date().addingTimeInterval(Relay.lifetime)
                    self?.save()
                }
            }
        }
    }

    private func myCard(for contact: Contact? = nil) throws -> ContactCard {
        try ContactCard(signing: identity, name: state.settings.displayName, timestamp: currentTimestamp(),
                        reachability: myReachability(for: contact))
    }

    private func helloPacket(replyRequested: Bool, keys: ChannelKeys, to contact: Contact, away: Bool = false,
                             receipt: Bool = false) -> Data? {
        // Not under keys whose link cell is still to be zeroed in the pad file (PADLINK.md §6.3).
        guard !padKeysHeldBack(contact.id) else { return nil }
        var flags: UInt8 = (replyRequested ? Hello.replyRequested : 0) | Hello.sendsReceipts | Hello.receivesMessages
        if away { flags |= Hello.away }
        if receipt { flags |= Hello.receipt }
        if isQuiet {
            flags |= Hello.doNotDisturb
            if state.settings.priorityContacts.contains(contact.id) { flags |= Hello.breaksThrough }
        }
        let hello = Hello(name: state.settings.displayName, timestamp: currentTimestamp(),
                          reachability: myReachability(for: contact),
                          flags: flags, heldOneTimeKeys: UInt16(clamping: contact.availableOneTimeKeys))
        return try? builder.seal(.hello, plaintext: hello.encoded, keys: keys)
    }

    private func sendHello(to contact: Contact, replyRequested: Bool = false, endpoints: [PeerPath],
                           candidates: [Candidate] = [], away: Bool = false, receipt: Bool = false) {
        guard let channel = self.directChannel(for: contact.id),
              let packet = helloPacket(replyRequested: replyRequested, keys: channel.keys, to: contact, away: away,
                                       receipt: receipt)
        else { return }
        for endpoint in endpoints { send(packet, via: endpoint) }
        sendToCandidates(packet, candidates)
    }

    private func sendToCandidates(_ packet: Data, _ candidates: [Candidate]) {
        guard let wire = shield(packet) else { return }
        for candidate in candidates where candidate.isRoutable { transport.send(wire, to: candidate) }
    }

    /// Sends over live links only.
    private func send(_ packet: Data, to senders: Set<SenderID>) {
        for sender in senders {
            if let link = links[sender] { send(packet, via: link.endpoint) }
        }
    }

    /// Control messages: use the live link if there is one, otherwise the last known candidates.
    private func sendAnyway(_ packet: Data, to contact: Contact) {
        if let link = links[contact.senderID] {
            send(packet, via: link.endpoint)
        } else {
            sendToCandidates(packet, contact.reachability.candidates)
        }
    }

    /// Our addresses or tokens changed: tell everyone we can reach.
    private func announceReachability() {
        guard !state.watchPrimary else { return }
        for contact in state.contacts {
            let endpoints = links[contact.senderID].map { [$0.endpoint] } ?? []
            sendHello(to: contact, replyRequested: endpoints.isEmpty, endpoints: endpoints,
                      candidates: endpoints.isEmpty ? contact.reachability.candidates : [])
        }
        publish()
    }

    /// A new Bonjour peer appeared; we cannot tell who it is, so greet each contact there.
    private func helloEveryone(at endpoint: PeerPath) {
        for contact in state.contacts.prefix(32) {
            sendHello(to: contact, replyRequested: true, endpoints: [endpoint])
        }
    }

    // MARK: - Relay and transfer history

    /// Records how a finished transmission went and leaves it in the relay for anyone it missed.
    private func finishOutgoing(_ t: Transmission, endPacket: Data?, endedAt: Date, done: @escaping () -> Void = {}) {
        var legs: [TransferRecord.Leg] = []
        var missed: [Contact] = []
        for member in t.channel.members {
            guard let contact = self.contact(id: member) else { continue }
            // Direct if we sent it on a live link and they confirmed it (a receipt, or going
            // away, after it ended). Peers on older builds send no receipts: a live link will do.
            let s = contact.senderID
            let confirmed = receiptSenders.contains(s)
                ? (lastReceipt[s] ?? .distantPast) >= endedAt.addingTimeInterval(-0.05)
                : links[s] != nil
            if t.delivered.contains(s), confirmed, let path = links[s]?.endpoint ?? lastPath[s] {
                legs.append(.init(peer: contact.name, route: PTTEngine.route(for: path), reason: heldNote(contact)))
            } else {
                missed.append(contact)
            }
        }
        var packets = t.backlog.packets
        if let endPacket { packets.append(endPacket) }
        let seconds = Double(t.nextFrameIndex) * Double(audio.captureCodec.frameMilliseconds) / 1000
        let channelName = displayName(of: t.channel)
        let channelID = t.channel.id

        // Anyone we couldn't reach directly goes to the relay, or gets a reason why not.
        var relayable: [(contact: Contact, mailbox: Data, payload: Data)] = []
        // One payload, built once, for every member who gets the relay copy.
        var shared: Data??
        func relayPayload() -> Data? {
            guard t.nextFrameIndex > 0 else { return nil }
            if shared == nil { shared = .some(Relay.encode(packets: shieldAll(packets))) }
            return shared ?? nil
        }
        for name in t.unsecured {
            legs.append(.init(peer: name, route: .failed,
                              reason: t.padHeld.contains(name)
                                ? "not sent: the link with them is being secured with the one-time pad"
                                : "not sent: the post-quantum link with them isn't set up yet (it sets itself up "
                                    + "the next time you're both online)"))
        }
        for contact in missed {
            let reason: String?
            let payload = relayPayload()
            if t.nextFrameIndex == 0 || payload == nil {
                reason = "nothing was recorded"
            } else if relay == nil {
                reason = "no direct connection, and the iCloud relay is unavailable (sign in to iCloud)"
            } else if !state.settings.relayEnabled {
                reason = "no direct connection, and the iCloud relay is off in Settings"
            } else if contact.reachability.relayMailbox == nil {
                reason = "no direct connection, and they haven't shared a relay mailbox yet (have them open the app)"
            } else {
                reason = nil
            }
            if var reason {
                if let wake = wakeOutcomes[contact.senderID] { reason += "; wake \(wake)" }
                legs.append(.init(peer: contact.name, route: .failed, reason: reason))
            } else if let mailbox = contact.reachability.relayMailbox, let payload {
                relayable.append((contact, mailbox, payload))
            }
        }

        guard let relay, !relayable.isEmpty else {
            if !legs.isEmpty {
                logTransfer(TransferRecord(date: Date(), outgoing: true, channel: channelName, seconds: seconds, legs: legs,
                                           channelID: t.channel.id))
            }
            done()
            return
        }
        let directLegs = legs
        var notes: [IdentityID: String] = [:]
        for (contact, _, _) in relayable { notes[contact.id] = heldNote(contact) }
        let pusher = apns   // read on our queue, used from the task
        Task { [weak self] in
            var relayedLegs: [TransferRecord.Leg] = []
            var uploads: [String: Date] = [:]
            for (contact, mailbox, payload) in relayable {
                do {
                    let name = try await relay.upload(payload: payload, tag: Relay.tag(mailbox: mailbox))
                    uploads[name] = Date().addingTimeInterval(Relay.lifetime)
                    relayedLegs.append(.init(peer: contact.name, route: .relay, reason: notes[contact.id]))
                    // Announce it ourselves: iCloud's own alert (a subscription) isn't always allowed.
                    // Not for someone on Do Not Disturb: their phone collects it quietly instead.
                    // Tell their watch, for when their iPhone is away (not on Do Not Disturb).
                    if notes[contact.id] == nil { pusher?.sendRelayNoticeToWatch(to: contact) }
                } catch {
                    log.error("Relay upload failed: \(String(describing: error), privacy: .public)")
                    relayedLegs.append(.init(peer: contact.name, route: .failed,
                                             reason: "iCloud relay upload failed: \(CloudRelay.describe(error))"))
                }
            }
            self?.queue.async {
                guard let self else { return }
                self.state.relayUploads.merge(uploads) { a, _ in a }
                self.logTransfer(TransferRecord(date: Date(), outgoing: true, channel: channelName, seconds: seconds,
                                                legs: directLegs + relayedLegs, channelID: channelID))
                done()
            }
        }
    }

    /// "held · Do Not Disturb" for a recipient whose phone will hold our message.
    private func heldNote(_ contact: Contact) -> String? {
        guard let quiet = state.peerQuiet.first(where: { $0.id == contact.id }), !quiet.breaksThrough else { return nil }
        return "held · Do Not Disturb"
    }

    /// Looks for relayed messages addressed to us and queues them for playback.
    /// Whether the app is on screen. In the background the notification service extension plays
    /// relayed messages (as the notification sound); the app must not play them a second time.
    func setForeground(_ foreground: Bool) {
        queue.async { [self] in
            isForeground = foreground
            adjustHousekeepingRate()
            if foreground {
                endLinger(sayAway: false)
                takeOverNow()
                fetchRelay()
                quietChanged()
                if heldAutoplayPending, !isQuiet { playHeld() }
                // Pad-sealed texts that arrived while the app was not on screen (PADLINK.md §8).
                openKeptPadTexts(cameToScreen: true)
                // Said every time the app comes up, for as long as it is true.
                if !kemWorks { emit(.message(PTTEngine.selfTestFailed)) }
            }
        }
    }

    /// A relay notification arrived while on screen: play the message live unless we already are.
    func claimRelayed(record: String) {
        queue.async { [self] in
            RelayInbox.forget(record: record)
            if !relayPlayed.contains(record) { relayRecordsSeen.remove(record) }
            fetchRelay(force: true)
        }
    }

    /// Plays a relayed message in full, e.g. when its notification is tapped.
    func replayRelayed(record: String) {
        queue.async { [self] in
            RelayInbox.forget(record: record)
            relayRecordsSeen.remove(record)
            fetchRelay(force: true)
        }
    }

    /// iCloud told us about a relayed message (proves the alert path works end to end).
    func noteRelayAlert() {
        queue.async { [self] in
            lastRelayAlert = Date()
            publish()
        }
    }

    func fetchRelay(force: Bool = false) {
        queue.async { [self] in
            guard !state.watchPrimary else { return }   // the watch collects them
            // In the background the notification extension handles the relay, except while a wake
            // keeps us running: then we play relayed audio live through PushToTalk.
            guard isForeground || pendingWake != nil, let relay, state.settings.relayEnabled,
                  state.relayMailbox != nil else { return }
            guard !relayFetchInFlight else {
                if force { relayRefetchPending = true }
                return
            }
            guard force || Date().timeIntervalSince(lastRelayFetch) > 5 else { return }
            relayFetchInFlight = true
            lastRelayFetch = Date()
            let tags = inboxTags()
            Task { [weak self] in
                let records = (try? await relay.fetch(tags: tags)) ?? []
                self?.queue.async {
                    guard let self else { return }
                    self.relayFetchInFlight = false
                    let heard = RelayInbox.heard()
                    for record in records where !self.relayRecordsSeen.contains(record.name) {
                        self.relayRecordsSeen.insert(record.name)
                        // Already played as a notification sound: just note it in Activity.
                        if let entry = heard.first(where: { $0.record == record.name }) {
                            // Played by the extension: take it out of the relay, or it comes back
                            // down with every poll until it expires.
                            Task { await relay.delete(recordName: record.name) }
                            if !entry.logged {
                                RelayInbox.markLogged(record: record.name)
                                self.logTransfer(TransferRecord(date: entry.date, outgoing: false, channel: entry.channel,
                                                                seconds: entry.seconds,
                                                                legs: [.init(peer: entry.talker, route: .relay)]))
                            }
                            // A wake was waiting for this one; it has been heard, so stop waiting.
                            if self.pendingWake != nil, self.rx == nil {
                                self.pendingWake = nil
                                self.ptt.setActiveRemoteParticipant(nil)
                            }
                            continue
                        }
                        guard let packets = try? Relay.decode(record.payload) else {
                            Task { await relay.delete(recordName: record.name) }
                            continue
                        }
                        self.relayPlayed.insert(record.name)
                        // Tell the notification extension not to play it a second time.
                        RelayInbox.markPlayedByApp(record: record.name)
                        self.relayQueue.append((record.name, packets))
                    }
                    if self.rx == nil && self.tx == nil { self.playNextRelayed() }
                    if self.relayRefetchPending {
                        self.relayRefetchPending = false
                        self.fetchRelay(force: true)
                    }
                }
            }
        }
    }

    private func playNextRelayed() {
        guard rx == nil, tx == nil, !relayQueue.isEmpty else { return }
        let next = relayQueue.removeFirst()
        let inner = next.packets.compactMap(unshield)
        if RelayInbox.isReplayedCopy(inner, record: next.record) {
            // An old message posted again under a new record: don't play it twice.
            log.notice("Skipped a replayed relay record")
            if !relayQueue.isEmpty { playNextRelayed() }
            return
        }
        let doneBefore = contentDone.count
        for packet in inner { handleInner(packet, from: nil, relayed: true) }
        if rx != nil || contentDone.count != doneBefore { RelayInbox.markRelayed(inner, record: next.record) }
        if let relay { Task { await relay.delete(recordName: next.record) } }
        // Not playable (e.g. not addressed to this device, or sealed to a deleted prekey): move on.
        if rx == nil, !relayQueue.isEmpty { playNextRelayed() }
    }

    private func refreshRelaySubscription() {
        guard let relay, state.settings.relayEnabled, state.relayMailbox != nil else { return }
        // Today's and yesterday's for every inbox, plus tomorrow's so midnight isn't missed.
        let tomorrow = Set(inboxTags(at: Date().addingTimeInterval(86400)))
        let tags = Array(Set(inboxTags()).union(tomorrow)).sorted()
        guard tags != subscribedTags else { return }
        subscribedTags = tags
        relayAlerts = "Setting up…"
        Task { [weak self] in
            do {
                try await relay.subscribe(tags: tags)
                self?.queue.async { self?.relayAlerts = "On"; self?.publish() }
            } catch {
                self?.queue.async {
                    guard let self else { return }
                    self.subscribedTags = []   // retry on the next housekeeping pass
                    self.relayAlerts = "Failed: \(CloudRelay.describe(error))"
                    self.publish()
                }
            }
        }
    }

    private func purgeExpiredRelayUploads() {
        guard let relay else { return }
        let now = Date()
        let expired = state.relayUploads.filter { $0.value < now }.map(\.key)
        guard !expired.isEmpty else { return }
        for name in expired { state.relayUploads[name] = nil }
        save()
        Task { for name in expired { await relay.delete(recordName: name) } }
    }

    private func logTransfer(_ record: TransferRecord) {
        if record.outgoing { emit(.delivery(record.legs)) }
        state.transfers.insert(record, at: 0)
        if state.transfers.count > 100 { state.transfers.removeLast(state.transfers.count - 100) }
        save()
    }

    func clearTransfers() {
        queue.async { [self] in
            state.transfers.removeAll()
            save()
        }
    }

    /// Classifies the path a packet took from its remote endpoint.
    static func route(for path: PeerPath?) -> Route {
        guard let path else { return .internet }
        guard case .udp(let endpoint) = path else { return .nearby }
        switch endpoint {
        case .service:
            return .nearby
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let address):
                let b = [UInt8](address.rawValue)
                guard b.count == 4 else { return .internet }
                if b[0] == 100 && (b[1] & 0xC0) == 64 { return .overlay }            // 100.64.0.0/10
                if b[0] == 10 || (b[0] == 172 && (b[1] & 0xF0) == 16) || (b[0] == 192 && b[1] == 168)
                    || (b[0] == 169 && b[1] == 254) { return .localNetwork }
                return .internet
            case .ipv6(let address):
                let b = [UInt8](address.rawValue)
                guard b.count == 16 else { return .internet }
                if let name = address.interface?.name, name.hasPrefix("awdl") || name.hasPrefix("llw") { return .nearby }
                if b[0] == 0xFD && b[1] == 0x7A && b[2] == 0x11 && b[3] == 0x5C { return .overlay } // Tailscale ULA
                if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return .localNetwork }     // link-local
                if (b[0] & 0xFE) == 0xFC { return .localNetwork }                      // ULA
                return .internet
            case .name:
                return .internet
            @unknown default:
                return .internet
            }
        default:
            return .internet
        }
    }

    private func displayName(of channel: Channel) -> String {
        guard channel.kind == .direct, let member = channel.members.first, let contact = self.contact(id: member) else {
            return channel.name
        }
        return contact.name
    }

    // MARK: - Helpers

    private func sendWire(_ wire: Data, via path: PeerPath) {
        switch path {
        case .udp(let endpoint): transport.send(wire, to: endpoint)
        case .nearby(let peer): nearby.send(wire, to: peer)
        }
    }

    /// Shields a packet and sends it on one path. Nothing leaves unshielded.
    private func send(_ packet: Data, via path: PeerPath) {
        if let wire = shield(packet) { sendWire(wire, via: path) }
    }

    // MARK: - Packet shield (PROTOCOL.md §6.6)

    /// Wraps an inner packet for the wire with a fresh random nonce, so the same packet never
    /// looks the same twice. Nil if we don't hold the key its header names.
    private func shield(_ packet: Data) -> Data? {
        guard let header = try? PacketHeader(packet: packet) else { return nil }
        let keys = channel(header.channelID)?.keys(forEpoch: header.epoch)
            ?? pendingJoinCodes.first { $0.joinKeys.channelID == header.channelID }?.joinKeys
            ?? liveJoinCodes.first { $0.joinKeys.channelID == header.channelID }?.joinKeys
        guard let keys, keys.epoch == header.epoch else {
            log.error("No key to shield a packet with")
            return nil
        }
        return try? PacketShield.shield(packet, keys: keys)
    }

    private func shieldAll(_ packets: [Data]) -> [Data] { packets.compactMap(shield) }

    /// Keys an incoming packet may be shielded with: every channel at every epoch we hold,
    /// plus our live group-join codes. The last one that worked is tried first.
    private var lastShieldKey: ChannelKeys?

    private func unshield(_ wire: Data) -> Data? {
        var candidates = state.channels.flatMap(\.shieldCandidates) + liveJoinCodes.map(\.joinKeys)
        if let last = lastShieldKey, let i = candidates.firstIndex(of: last) {
            candidates.swapAt(0, i)
        }
        guard let opened = PacketShield.unshield(wire, candidates: candidates) else { return nil }
        lastShieldKey = opened.keys
        return opened.inner
    }

    /// The burst secret of our session with a sender at an epoch: mixed into every envelope.
    private var pairSecrets: PairSecretLookup {
        { [self] sender, epoch in
            contact(sender).flatMap { directChannel(for: $0.id)?.session?.keys(forEpoch: epoch)?.burstSecret }
        }
    }

    private func isLinked(_ sender: SenderID) -> Bool {
        guard let link = links[sender] else { return false }
        return Date().timeIntervalSince(link.lastHeard) < PTTEngine.linkFreshness
    }

    private func contact(_ sender: SenderID) -> Contact? { contactsBySender[sender].map { state.contacts[$0] } }
    private func contact(id: IdentityID) -> Contact? { contact(id.senderID) }
    private func channel(_ id: ChannelID) -> Channel? { channelIndex[id].map { state.channels[$0] } }
    private var selectedChannel: Channel? { state.settings.selectedChannel.flatMap(channel) }

    private func directChannel(for contact: IdentityID) -> Channel? {
        state.channels.first { $0.kind == .direct && $0.members == [contact] }
    }

    private func audioOrNotify(_ tone: Tone, title: String, body: String) {
        if audioActive { audio.play(tone) }
        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState != .active else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func rebuildIndexes() {
        contactsBySender = Dictionary(state.contacts.enumerated().map { ($1.senderID, $0) }, uniquingKeysWith: { a, _ in a })
        channelIndex = Dictionary(state.channels.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        blockedSenders = Set(state.blocked.map { $0.id.senderID })
    }

    /// Persists the state (encoded here, written off this queue) and shows it. The expensive
    /// copies for the notification extension and the watch are coalesced: at most one every
    /// couple of seconds, and only when something they need changed (`flushSyncs`).
    private func save() {
        rebuildIndexes()
        Store.save(state)
        publish()
        scheduleSyncs()
    }

    /// Like `save`, but the state is on disk when this returns, and false if it couldn't be
    /// written. It makes the engine queue wait for the disk, so it is only for what a relaunch
    /// must not forget once the other side has been told: a completed key exchange.
    private func saveNow() -> Bool {
        rebuildIndexes()
        let written = Store.saveNow(state)
        publish()
        scheduleSyncs()
        return written
    }

    private var syncsPending = false
    private var syncTimer: DispatchSourceTimer?
    /// How long saves are batched before the extension snapshot and watch copy are refreshed.
    static let syncDelay: TimeInterval = 2

    private func scheduleSyncs() {
        guard !syncsPending else { return }
        syncsPending = true
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + PTTEngine.syncDelay, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.flushSyncs() }
        timer.resume()
        syncTimer = timer
    }

    /// Writes the extension snapshot and the watch copy now, if anything changed. Called by the
    /// coalescing timer, and before the app goes quiet (background, linger end).
    private func flushSyncs() {
        syncTimer?.cancel()
        syncTimer = nil
        syncsPending = false
        syncWatch()
        syncInbox()
    }

    /// What the extension and the watch work from: the same keys, contacts and channels, with
    /// the contacts' per-HELLO ordering timestamps zeroed so a keep-alive never looks like a change.
    ///
    /// `forWatch`: the watch seals voice by itself with its copy of a session, and knows nothing
    /// about pads. So its copy leaves out the session of a contact whose one-time pad is
    /// established but not yet mixed in (PADLINK.md §7.3 rule 2): to the watch that link is
    /// then not secured, and it sends nothing on it. (No such contact: the same channels.)
    private func syncPayload(relayMailbox: Data?, pushKey: PushKey?, forWatch: Bool = false) -> WatchSync {
        var channels = state.channels
        if forWatch {
            for i in channels.indices where channels[i].kind == .direct {
                if let member = channels[i].members.first, padHolds(member) { channels[i].session = nil }
            }
        }
        return WatchSync(signingSeed: identity.signingSeed, keyAgreementSeed: identity.keyAgreementSeed,
                         prekeys: prekeys.store, displayName: state.settings.displayName,
                         contacts: state.contacts.map(\.forSync), channels: channels,
                         selectedChannel: state.settings.selectedChannel,
                         relayMailbox: relayMailbox, pushKey: pushKey, oneTimeKeys: prekeys.oneTime,
                         blocked: state.blocked.isEmpty ? nil : state.blocked.map(\.id),
                         joinCodesLive: !liveJoinCodes.isEmpty)
    }

    /// Shares what the notification service extension needs to open relayed messages (our keys,
    /// contacts and channels) through the Keychain access group, only when it changed.
    private func syncInbox() {
        let snapshot = syncPayload(relayMailbox: state.relayMailbox, pushKey: nil)
        guard snapshot != lastInboxSnapshot else { return }
        lastInboxSnapshot = snapshot
        RelayInbox.saveSnapshot(snapshot)
    }

    /// Tells the watch to delete the identity and keys it holds.
    var onWatchWipe: (() -> Void)?
    private var watchWiped = false

    /// Mirrors what a standalone watch needs, only when it changed.
    private func syncWatch() {
        guard state.settings.standaloneWatch else {
            // Turned off: the watch must not keep acting as us.
            if !watchWiped, let onWatchWipe {
                watchWiped = true
                lastWatchSync = nil
                onWatchWipe()
            }
            return
        }
        watchWiped = false
        // A key shared by link, else the one bundled into this build: without it the watch can
        // leave messages in the relay but wake nobody. Read once; a link install resets it.
        if cachedPushKey == nil { cachedPushKey = PushKeyKeychain.load() ?? PushKey.fromBundle() }
        let sync = syncPayload(relayMailbox: relay != nil && state.settings.relayEnabled ? state.relayMailbox : nil,
                               pushKey: cachedPushKey, forWatch: true)
        guard sync != lastWatchSync, let data = try? JSONEncoder().encode(sync) else { return }
        lastWatchSync = sync
        onWatchSync?(data)
    }

    private var cachedPushKey: PushKey?

    // MARK: - Watch hand-off

    /// Tells the watch this phone has taken over.
    var onPhoneClaim: ((Date) -> Void)?

    /// The watch app was opened: the watch takes over until this phone's app is opened. We tell
    /// linked contacts we're away and stop linking, playing, fetching the relay and taking wakes.
    func watchClaimed(at date: Date) {
        queue.async { [self] in
            guard !state.watchPrimary, date > (state.lastPhoneClaim ?? .distantPast) else { return }
            for (sender, link) in links where isLinked(sender) {
                if let contact = self.contact(sender) { sendHello(to: contact, endpoints: [link.endpoint], away: true) }
            }
            links = [:]
            state.watchPrimary = true
            RelayInbox.setHandedOff(true)
            save()
            emit(.message("Using your Apple Watch while its NXTPTT app is open."))
        }
    }

    /// The watch app closed: the phone takes back over at once.
    func watchHandedBack() {
        queue.async { [self] in
            guard state.watchPrimary else { return }
            takeOverNow()
        }
    }

    /// This phone takes over again (its app was opened, or talk pressed). Always tells the watch,
    /// with the time, so a claim that crossed ours in flight loses.
    func takeOverFromWatch() {
        queue.async { [self] in takeOverNow() }
    }

    /// On `queue`.
    private func takeOverNow() {
        let now = Date()
        state.lastPhoneClaim = now
        onPhoneClaim?(now)
        guard state.watchPrimary else {
            save()
            return
        }
        state.watchPrimary = false
        RelayInbox.setHandedOff(false)
        save()
        announceReachability()
        fetchRelay()
    }

    /// The paired watch app's push token (from the watch, over WatchConnectivity). Shared with
    /// contacts so they can tell the watch about relayed messages when this iPhone is away.
    func setWatchToken(_ token: Data) {
        queue.async { [self] in
            guard token != state.watchToken else { return }
            state.watchToken = token
            save()
            announceReachability()
        }
    }

    /// Re-sends the watch sync (e.g. after the watch app is reinstalled).
    func resyncWatch() {
        queue.async { [self] in
            lastWatchSync = nil
            cachedPushKey = nil
            watchWiped = false
            syncWatch()
        }
    }

    private var lastOnline: Set<IdentityID> = []

    private func onlinePeers() -> Set<IdentityID> {
        Set(state.contacts.filter { isLinked($0.senderID) }.map(\.id))
    }

    private func publishIfOnlineChanged() {
        if onlinePeers() != lastOnline { publish() }
    }

    /// Held messages and the replayable one live in files; publish() runs often, on the audio
    /// queue, so read them at most every couple of seconds.
    private var diskCache: (at: Date, held: [RelayInbox.Held], replay: RelayInbox.LastReceived?, padWaiting: Int)?

    private func diskInfo() -> (held: [RelayInbox.Held], replay: RelayInbox.LastReceived?, padWaiting: Int) {
        if let cache = diskCache, Date().timeIntervalSince(cache.at) < 2 { return (cache.held, cache.replay, cache.padWaiting) }
        let held = RelayInbox.heldMessages()
        let replay = RelayInbox.replayableInfo()
        // Pad-sealed texts kept for when the app is on screen: how many, never what.
        let padWaiting = RelayInbox.padEnvelopes().count
        diskCache = (Date(), held, replay, padWaiting)
        return (held, replay, padWaiting)
    }

    private func publish() {
        adjustHousekeepingRate()
        var snapshot = EngineSnapshot()
        snapshot.contacts = state.contacts
        snapshot.linkLog = linkLog
        snapshot.linkResets = Dictionary(state.linkResets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        snapshot.channels = state.channels
        snapshot.settings = state.settings
        if let t = tx {
            snapshot.talk = .transmitting(t.channel.id)
        } else if let r = rx {
            snapshot.talk = .receiving(r.channel.id, talker: r.talker)
            snapshot.receivingRoute = r.route
        }
        lastOnline = onlinePeers()
        snapshot.onlinePeers = lastOnline
        snapshot.usingWatch = state.watchPrimary
        snapshot.lastPhoneClaim = state.lastPhoneClaim
        for contact in state.contacts where lastOnline.contains(contact.id) {
            snapshot.peerRoutes[contact.id] = PTTEngine.route(for: links[contact.senderID]?.endpoint)
        }
        snapshot.candidates = transport.localCandidates
        snapshot.pushToTalkAvailable = ptt.isAvailable
        snapshot.wakeAvailable = apns != nil
        snapshot.localIdentity = identity.publicIdentity
        snapshot.transfers = state.transfers
        snapshot.relayAvailable = relay != nil
        snapshot.relayAlerts = relay == nil ? "iCloud unavailable" : (state.settings.relayEnabled ? relayAlerts : "Relay off")
        snapshot.lastRelayAlert = lastRelayAlert
        snapshot.lastWakeSent = lastWakeSent
        snapshot.hasPushToken = state.pttToken != nil
        snapshot.lastWakeReceived = lastWakeReceived
        let disk = diskInfo()
        snapshot.held = disk.held
        snapshot.playingHeld = rx?.heldID != nil || !heldQueue.isEmpty
        snapshot.pendingJoins = pendingJoinCodes.map {
            PendingJoin(id: $0.groupID, group: $0.groupName, inviter: $0.inviter.name.isEmpty ? "the inviter" : $0.inviter.name)
        }
        snapshot.joinRequests = heldJoins.map { held in
            let group = self.channel(held.groupID)
            return JoinRequest(id: held.key, group: group?.name ?? "Talk group",
                               name: held.card.name.isEmpty ? "Someone" : held.card.name,
                               members: (group?.members ?? []).compactMap { self.contact(id: $0)?.name })
        }
        snapshot.peerQuiet = Dictionary(state.peerQuiet.map { ($0.id, $0.breaksThrough) }, uniquingKeysWith: { a, _ in a })
        snapshot.blocked = state.blocked
        snapshot.pad = padStatuses()
        snapshot.padMessages = padMessages
        snapshot.padWaiting = disk.padWaiting
        if let last = disk.replay {
            snapshot.replayable = ReplayableInfo(talker: last.talker, seconds: last.seconds, date: last.date)
        }
        DispatchQueue.main.async { [weak self] in self?.onSnapshot?(snapshot) }
    }

    private func emit(_ event: EngineEvent) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
}

/// The result of handling a wake push, handed from the engine queue to PushToTalk's thread.
private final class WakeAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var _name: String?
    private var finished = false
    private var late = false

    var name: String? { lock.withLock { _name } }

    /// Engine side: records the answer; true if PushToTalk already gave up waiting for it.
    func finish(_ name: String?) -> Bool {
        lock.withLock {
            _name = name
            finished = true
            return late
        }
    }

    /// PushToTalk side, after waiting too long: the answer if it arrived just now, else marks it late.
    func timeOut() -> (finished: Bool, name: String?) {
        lock.withLock {
            if finished { return (true, _name) }
            late = true
            return (false, nil)
        }
    }
}

// MARK: - Text and picture messages (PROTOCOL.md §7.1)

/// What the message screens learn from the engine.
enum ContentEvent {
    case received(ReceivedContent)
    /// How one of ours went, once that is settled.
    case sent(id: UUID, legs: [TransferRecord.Leg])
}

/// A text or picture that arrived, whole.
struct ReceivedContent {
    /// The burst's message ID, hex: copies of the same message (live, then from the relay) share it.
    let burst: String
    let channelID: ChannelID
    let from: IdentityID
    let fromName: String
    let codec: VoiceCodecID
    let data: Data
    let date: Date
    let route: Route
    /// For its notification: who sent it ("Sam", or "Sam · Crew" in a talk group).
    let title: String
    /// The sender is held by Do Not Disturb: announce it without a sound.
    let quiet: Bool
    /// The sender's delete timer and keep flag.
    let options: ContentOptions
    /// It came on a talk group.
    let group: Bool
}

extension PTTEngine {
    /// Packets per batch for a picture, and the gap between batches, so a few hundred packets
    /// don't all hit the socket at once.
    fileprivate static let contentBatch = 16
    fileprivate static let contentGapMs = 15
    /// An item that hasn't come together is kept this long, so its relay copy can still finish it.
    fileprivate static let contentRxLifetime: TimeInterval = 600
    /// A finished item's burst key is kept this long, to answer a resend with its receipt again.
    fileprivate static let contentKeyLifetime: TimeInterval = 15

    /// Sends a text (UTF-8) or a picture (JPEG) to everyone on a channel. `id` names it in the
    /// `.sent` event that says how it went.
    func sendContent(_ data: Data, codec: VoiceCodecID, on channelID: ChannelID, id: UUID,
                     options: ContentOptions = .init()) {
        queue.async { [self] in startContent(data, codec: codec, on: channelID, id: id, options: options) }
    }

    fileprivate func reportContent(_ id: UUID, _ legs: [TransferRecord.Leg]) {
        let event = ContentEvent.sent(id: id, legs: legs)
        DispatchQueue.main.async { [weak self] in self?.onContent?(event) }
    }

    fileprivate static func unsecuredLeg(_ name: String, padHeld: Bool) -> TransferRecord.Leg {
        .init(peer: name, route: .failed,
              reason: padHeld
                ? "not sent: the link with them is being secured with the one-time pad"
                : "not sent: the post-quantum link with them isn't set up yet (it sets itself up "
                    + "the next time you're both online)")
    }

    fileprivate func startContent(_ data: Data, codec: VoiceCodecID, on channelID: ChannelID, id: UUID,
                                  options: ContentOptions) {
        guard var channel = self.channel(channelID) else {
            reportContent(id, [.init(peer: "", route: .failed, reason: "that conversation no longer exists")])
            return
        }
        guard let chunks = ContentBurst.chunks(data, codec: codec) else {
            reportContent(id, [.init(peer: displayName(of: channel), route: .failed,
                                     reason: codec == .text ? "the text is too long" : "the picture is too big")])
            return
        }
        // Sealed exactly like a voice burst: a fresh burst key to each member, through one of
        // their one-time keys (else their signed prekey) and our post-quantum session secret.
        var targets: [SealTarget] = []
        var secured: [IdentityID] = []
        var unsecured: [String] = []
        var padHeld: Set<String> = []
        for member in channel.members {
            guard let i = contactsBySender[member.senderID] else { continue }
            if let target = sealTarget(forContactAt: i) {
                targets.append(target)
                secured.append(member)
            } else {
                let contact = state.contacts[i]
                unsecured.append(contact.name)
                if padHolds(contact.id) { padHeld.insert(contact.name) }
                noteLink(contact.id, "message: can't send yet, \(securingReason(contact))")
                rekeyIfDue(contact)
            }
        }
        guard !targets.isEmpty else {
            reportContent(id, unsecured.map { PTTEngine.unsecuredLeg($0, padHeld: padHeld.contains($0)) })
            return
        }
        save()   // one-time keys were used up
        channel.members = secured
        do {
            let burst = MessageID.random()
            let outgoing = try OutgoingBurst(identity: identity, channelID: channel.id, burstID: burst,
                                             timestamp: currentTimestamp(), targets: targets, codec: codec,
                                             sampleRate: options.rawValue, frameMilliseconds: 0)
            let group = channel.kind == .group
            var packets = [try builder.seal(.burstStart, plaintext: outgoing.start.encoded, keys: channel.keys,
                                            messageID: burst)]
            for (i, chunk) in chunks.enumerated() {
                packets.append(try builder.sealBurst(.voice, plaintext: VoiceBody.encode([chunk]), keys: channel.keys,
                                                     burstID: burst, burstKey: outgoing.burstKey, seq: UInt32(i),
                                                     group: group))
            }
            let end = BurstEnd(timestamp: currentTimestamp(), frameCount: UInt32(chunks.count))
            packets.append(try builder.sealBurst(.burstEnd, plaintext: end.encoded, keys: channel.keys, burstID: burst,
                                                 burstKey: outgoing.burstKey, seq: UInt32(chunks.count), group: group))
            var c = ContentSend(localID: id, channel: channel, burst: burst, codec: codec, packets: packets)
            c.unsecured = unsecured
            c.padHeld = padHeld
            for member in channel.members {
                guard let contact = self.contact(id: member) else { continue }
                if isLinked(contact.senderID), links[contact.senderID] != nil {
                    c.delivered.insert(contact.senderID)
                } else {
                    // Their last known addresses may still work: if they answer, it goes straight
                    // to them (deliverContent); otherwise it goes through the relay.
                    sendHello(to: contact, replyRequested: true, endpoints: [],
                              candidates: contact.reachability.candidates)
                }
            }
            contentSends[burst] = c
            let duration = transmitContent(packets, to: c.delivered)
            contentSends[burst]?.endedAt = Date().addingTimeInterval(duration)
            // From the lock screen iOS may suspend us soon: ask for time to settle delivery.
            let background = UIApplication.shared.beginBackgroundTask(withName: "Deliver message")
            queue.asyncAfter(deadline: .now() + duration + PTTEngine.receiptWait) { [weak self] in
                guard let self else {
                    UIApplication.shared.endBackgroundTask(background)
                    return
                }
                self.checkContent(burst) { UIApplication.shared.endBackgroundTask(background) }
            }
        } catch {
            log.error("Could not seal a message: \(error.localizedDescription, privacy: .public)")
            reportContent(id, [.init(peer: displayName(of: channel), route: .failed, reason: "it could not be sealed")])
        }
    }

    /// Sends a whole item over live links, in batches. Returns how long that takes.
    @discardableResult
    fileprivate func transmitContent(_ packets: [Data], to senders: Set<SenderID>) -> TimeInterval {
        guard !senders.isEmpty, let start = packets.first, let end = packets.last, packets.count >= 3 else { return 0 }
        send(start, to: senders)
        let rest = Array(packets.dropFirst())
        let batches = stride(from: 0, to: rest.count, by: PTTEngine.contentBatch).map {
            Array(rest[$0 ..< min($0 + PTTEngine.contentBatch, rest.count)])
        }
        // The start once more just before the chunks, so a lost first copy doesn't cost the item.
        for (n, batch) in batches.enumerated() {
            queue.asyncAfter(deadline: .now() + .milliseconds(30 + PTTEngine.contentGapMs * n)) { [weak self] in
                guard let self else { return }
                if n == 0 { self.send(start, to: senders) }
                for packet in batch { self.send(packet, to: senders) }
            }
        }
        // The end twice more after the last batch; receivers drop the copies.
        let last = 30 + PTTEngine.contentGapMs * batches.count
        for k in 1...2 {
            queue.asyncAfter(deadline: .now() + .milliseconds(last + 40 * k)) { [weak self] in
                self?.send(end, to: senders)
            }
        }
        return Double(last + 80) / 1000
    }

    /// A member just became reachable: they get every item still being delivered.
    fileprivate func deliverContent(to sender: SenderID) {
        for (burst, c) in contentSends where !c.delivered.contains(sender)
            && c.channel.members.contains(where: { $0.senderID == sender }) {
            contentSends[burst]?.delivered.insert(sender)
            transmitContent(c.packets, to: [sender])
        }
    }

    fileprivate func noteContentReceipts(_ burst: MessageID) {
        guard var c = contentSends[burst] else { return }
        // Their receipt goes out when the item is whole, so it can't come before we sent the end.
        let since = c.endedAt.addingTimeInterval(-0.3)
        for s in c.delivered where (contentReceiptAt[s] ?? .distantPast) >= since { c.confirmed.insert(s) }
        contentSends[burst] = c
    }

    /// After the item went out: anyone still live who didn't confirm it gets it once more (a
    /// chunk may have been lost); then delivery is settled.
    fileprivate func checkContent(_ burst: MessageID, done: @escaping () -> Void) {
        noteContentReceipts(burst)
        guard let c = contentSends[burst] else {
            done()
            return
        }
        let again = c.delivered.subtracting(c.confirmed).filter { links[$0] != nil }
        guard !c.resent, !again.isEmpty else {
            finishContent(burst, done: done)
            return
        }
        contentSends[burst]?.resent = true
        let duration = transmitContent(c.packets, to: again)
        contentSends[burst]?.endedAt = Date().addingTimeInterval(duration)
        queue.asyncAfter(deadline: .now() + duration + PTTEngine.receiptWait) { [weak self] in
            guard let self else {
                done()
                return
            }
            self.noteContentReceipts(burst)
            self.finishContent(burst, done: done)
        }
    }

    /// Says how it went, and leaves it in the iCloud relay for anyone it didn't reach directly.
    fileprivate func finishContent(_ burst: MessageID, done: @escaping () -> Void) {
        guard let c = contentSends.removeValue(forKey: burst) else {
            done()
            return
        }
        var legs: [TransferRecord.Leg] = []
        var missed: [Contact] = []
        for member in c.channel.members {
            guard let contact = self.contact(id: member) else { continue }
            let s = contact.senderID
            if c.confirmed.contains(s), let path = links[s]?.endpoint ?? lastPath[s] {
                legs.append(.init(peer: contact.name, route: PTTEngine.route(for: path)))
            } else {
                missed.append(contact)
            }
        }
        for name in c.unsecured { legs.append(PTTEngine.unsecuredLeg(name, padHeld: c.padHeld.contains(name))) }
        var relayable: [(contact: Contact, mailbox: Data)] = []
        let payload = missed.isEmpty ? nil : Relay.encode(packets: shieldAll(c.packets))
        for contact in missed {
            var reason: String?
            if payload == nil {
                reason = "it is too big for the iCloud relay"
            } else if relay == nil {
                reason = "no direct connection, and the iCloud relay is unavailable (sign in to iCloud)"
            } else if !state.settings.relayEnabled {
                reason = "no direct connection, and the iCloud relay is off in Settings"
            } else if contact.reachability.relayMailbox == nil {
                reason = "no direct connection, and they haven't shared a relay mailbox yet (have them open the app)"
            }
            if let reason {
                legs.append(.init(peer: contact.name, route: .failed, reason: reason))
            } else if let mailbox = contact.reachability.relayMailbox {
                relayable.append((contact, mailbox))
            }
        }
        guard let relay, let payload, !relayable.isEmpty else {
            reportContent(c.localID, legs)
            done()
            return
        }
        let directLegs = legs
        // An older NXT on their side takes the relay copy but can't show it: say so.
        var notes: [IdentityID: String] = [:]
        for (contact, _) in relayable where contact.receivesMessages != true {
            notes[contact.id] = "they may need the NXT update to see it"
        }
        let id = c.localID
        Task { [weak self] in
            var relayedLegs: [TransferRecord.Leg] = []
            var uploads: [String: Date] = [:]
            for (contact, mailbox) in relayable {
                do {
                    let name = try await relay.upload(payload: payload, tag: Relay.tag(mailbox: mailbox))
                    uploads[name] = Date().addingTimeInterval(Relay.lifetime)
                    relayedLegs.append(.init(peer: contact.name, route: .relay, reason: notes[contact.id]))
                } catch {
                    relayedLegs.append(.init(peer: contact.name, route: .failed,
                                             reason: "iCloud relay upload failed: \(CloudRelay.describe(error))"))
                }
            }
            self?.queue.async {
                guard let self else { return }
                self.state.relayUploads.merge(uploads) { a, _ in a }
                self.save()
                self.reportContent(id, directLegs + relayedLegs)
                done()
            }
        }
    }

    /// Text and picture bursts, from any path; false for anything else (voice goes on as before).
    fileprivate func handleContent(_ inbound: InboundPacket, from endpoint: PeerPath?, relayed: Bool) -> Bool {
        let burst = inbound.header.messageID
        let sender = inbound.header.senderID
        switch inbound.message {
        case .burstStart(let start):
            guard start.codec.isContent else { return false }
            if contentDone[burst] != nil {
                contentReceipt(burst, to: sender, at: endpoint)
                return true
            }
            if contentRx[burst] == nil {
                contentRx[burst] = ContentReception(channel: inbound.channel, sender: sender, codec: start.codec,
                                                    options: ContentOptions(rawValue: start.sampleRate),
                                                    assembly: ContentAssembly(codec: start.codec),
                                                    route: relayed ? .relay : PTTEngine.route(for: endpoint))
            }
            // Chunks that overtook the start.
            for (packet, from) in earlyPackets.take(burst) { handleInner(packet, from: from) }
            return true
        case .voice(let index, let frames):
            if let done = contentDone[burst], done.sender == sender {
                contentReceipt(burst, to: sender, at: endpoint)
                return true
            }
            guard var r = contentRx[burst], r.sender == sender else { return false }
            r.assembly.add(index: index, frames: frames)
            contentRx[burst] = r
            completeContent(burst, from: endpoint)
            return true
        case .burstEnd(let end):
            if let done = contentDone[burst], done.sender == sender {
                contentReceipt(burst, to: sender, at: endpoint)
                return true
            }
            guard var r = contentRx[burst], r.sender == sender else { return false }
            r.assembly.end(frameCount: end.frameCount)
            contentRx[burst] = r
            completeContent(burst, from: endpoint)
            return true
        default:
            return false
        }
    }

    fileprivate func completeContent(_ burst: MessageID, from endpoint: PeerPath?) {
        guard let r = contentRx[burst] else { return }
        let data = r.assembly.assembled()
        if r.assembly.isBroken || (r.assembly.isComplete && data == nil) {
            // Nothing an honest sender makes: drop it, and send no receipt.
            contentRx[burst] = nil
            processor.forgetBurst(sender: r.sender, burst: burst)
            if let contact = self.contact(r.sender) { noteLink(contact.id, "dropped a malformed message") }
            return
        }
        guard let data else { return }
        contentRx[burst] = nil
        contentDone[burst] = ContentDone(sender: r.sender, at: Date())
        // The whole message is here: its one-time key goes now.
        if let keyID = oneTimeKeyForBurst.removeValue(forKey: burst) {
            prekeys.oneTime.consume(keyID)
            saveOneTimeKeys()
        }
        contentReceipt(burst, to: r.sender, at: endpoint)
        guard let contact = self.contact(r.sender) else { return }
        let title = r.channel.kind == .group ? "\(contact.name) · \(displayName(of: r.channel))" : contact.name
        let item = ReceivedContent(burst: burst.description, channelID: r.channel.id, from: contact.id,
                                   fromName: contact.name, codec: r.codec, data: data, date: Date(), route: r.route,
                                   title: title, quiet: holds(r.sender), options: r.options,
                                   group: r.channel.kind == .group)
        // The message store announces it (pop-up and sound) unless its conversation is on screen.
        DispatchQueue.main.async { [weak self] in self?.onContent?(.received(item)) }
    }

    /// Tells the sender a finished item arrived (again, if they resend it). Live paths only.
    fileprivate func contentReceipt(_ burst: MessageID, to sender: SenderID, at endpoint: PeerPath?) {
        guard let endpoint, var done = contentDone[burst], Date().timeIntervalSince(done.lastReceipt) > 0.5,
              let contact = self.contact(sender) else { return }
        done.lastReceipt = Date()
        contentDone[burst] = done
        sendHello(to: contact, endpoints: [endpoint], receipt: true)
    }

    fileprivate func expireContent(now: Date) {
        for (burst, r) in contentRx where now.timeIntervalSince(r.startedAt) > PTTEngine.contentRxLifetime {
            contentRx[burst] = nil
            processor.forgetBurst(sender: r.sender, burst: burst)
        }
        for (burst, done) in contentDone {
            let age = now.timeIntervalSince(done.at)
            if age > Relay.lifetime {
                contentDone[burst] = nil
            } else if age > PTTEngine.contentKeyLifetime, !done.keyForgotten {
                processor.forgetBurst(sender: done.sender, burst: burst)
                contentDone[burst]?.keyForgotten = true
            }
        }
    }
}
