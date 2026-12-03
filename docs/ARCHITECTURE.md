# NXTPTT Architecture

NXTPTT is a Nextel-style push-to-talk app for iPhone, iPad and Apple Watch
(iOS 26 / watchOS 26; Android and Wear OS later). Its hard requirements shape
everything below:

1. **No server of our own.** No signaling server, no relay, no database.
2. **End-to-end encrypted** direct channels and talk groups.
3. **Receive in the background.** A locked phone in your pocket must chirp
   when someone keys up.
4. **Cross-platform wire protocol.** Android/Wear OS must be able to implement
   the same protocol later ([PROTOCOL.md](PROTOCOL.md), version 2; the threat
   model is in [SECURITY.md](SECURITY.md)).

## The honest constraint: iOS background execution

iOS suspends a backgrounded app within seconds. A suspended app has no
sockets and cannot hear a peer. Without a server there are two ways to
receive in the background:

| Approach | How it works | Cost |
| --- | --- | --- |
| **PushToTalk framework + direct APNs** (default) | The talker's phone sends an Apple Push Notification (`pushtotalk` type) straight to Apple, addressed to each listener. iOS wakes the listener's app, which connects back to the talker and plays the audio. | The APNs signing key (`.p8`) ships inside the app, so every copy of the app can sign pushes. See "APNs key" below. |
| **iCloud relay + notification extension** (no key needed) | The talker leaves the encrypted burst in the iCloud relay. iCloud notifies the listener, and a notification service extension opens the burst with a Keychain-shared copy of the listener's keys and plays it as the notification sound. | Not live: a few seconds' delay, at most 30 seconds of audio per notification, and it follows the ring/silent switch and Focus. |

(An earlier "always listening" mode kept an audio session, and so the microphone, open to stay alive. It was removed.)

Apple's servers (APNs) are infrastructure we use, not a server we run. That
is the "serverless" line this design holds.

### APNs key

APNs needs a JWT signed with an Apple Developer `.p8` key. Normally only a
server holds that key. Here every phone in your group holds it. It gets there
in one of two ways:

- **Bundled at build time (every public build).** The TestFlight workflow puts
  the key in every build it uploads, so two strangers who install from the
  App Store can wake each other's phones with no setup. The key can be
  rotated ([SETUP.md](SETUP.md)).
- **Shared in the app.** For development builds without a bundled key, one
  person enters the key once, and the app shows it as a QR code or link that
  friends scan (**Contacts → + → Join a group**). The key then lives in each
  phone's Keychain. Ad-hoc builds from GitHub Pages leave the key out unless
  the repository variable `BUNDLE_APNS_KEY` is set.

What someone who obtains the key can and cannot do:

- **Can:** send pushes to NXTPTT users whose push tokens they know, which could
  wake their phones, and put text on the lock screen under the app's name.
  Tokens travel only inside encrypted NXTPTT traffic and in signed contact
  cards.
- **Cannot:** read or inject audio. Every wake payload and voice frame is
  encrypted and authenticated with channel keys the attacker does not have.
  A forged wake fails to decrypt, and the app clears it straight away.
- **Mitigation:** restrict the key to the Production environment and the
  app's topic, if the developer portal offers that. If the key leaks, revoke
  it and share a new one.

If this trade stops being acceptable, the wake path is isolated in
`APNsClient`, so a tiny relay (for example a Cloudflare Worker) can replace it
without touching anything else.

## Distribution

The public app ships through **TestFlight and the App Store**, built by the
TestFlight workflow from `main` ([SETUP.md](SETUP.md)). **Ad-hoc distribution
from GitHub Pages** remains for private builds: a GitHub Actions workflow signs
an ad-hoc IPA and publishes an `itms-services` install page. Only devices whose
UDIDs are registered in the Apple Developer account can install it, up to 100
iPhones per year.

## System overview

```
┌──────────── iPhone ────────────┐          ┌──────────── iPhone ────────────┐
│ SwiftUI ─ PTTEngine            │          │ PTTEngine ─ SwiftUI            │
│            ├ FloorControl      │  UDP     │            ├ JitterBuffer      │
│            ├ AudioEngine(Opus) │◀────────▶│            ├ AudioEngine       │
│            ├ UDPTransport ─────┼─ direct ─┼────────────┤ UDPTransport      │
│            │  (Bonjour/AWDL,   │  (LAN,   │            │                   │
│            │   IPv4/IPv6)      │  AWDL,   │            │                   │
│            ├ PushToTalk (PT)   │  internet)            ├ PushToTalk        │
│            └ APNsWaker ────────┼──▶ Apple APNs ──wake──▶ (system wakes app)│
│ WatchBridge ◀─WatchConnectivity│          └────────────────────────────────┘
└──────────┬─────────────────────┘
           │ hold-to-talk, audio, "who's talking"
      ┌────▼─────┐
      │ Watch app│
      └──────────┘
```

### Modules

| Module | Location | Platform-neutral? | Role |
| --- | --- | --- | --- |
| `EPTTCore` | `Packages/EPTTCore` | Yes (also builds on Linux) | Identity, contact cards, channel model, crypto, packet codec, TLV, floor control, jitter buffer, burst backlog, STUN codec, APNs request builder, peer directory |
| `NXTPTT` (iOS app) | `App/iOS` | No | SwiftUI UI, `PTTEngine` orchestrator, PushToTalk integration, audio I/O and Opus, `UDPTransport` (Network.framework), APNs HTTP/2 client, persistence, Watch bridge |
| `NXTPTT Watch` | `App/Watch` | No | Hold-to-talk remote: channel picker, mic capture sent to the phone, talker display, haptics |

Everything that has to match across platforms (bytes on the wire, keys, the
floor-control rules) lives in `EPTTCore` and is pinned by test vectors that a
Python reference implementation generates (`tools/reference`). An Android
port reimplements `EPTTCore` in Kotlin and must pass the same vectors.

## Identity and trust

- Each device creates an **Ed25519 signing key** (identity) and an **X25519
  key-agreement key**. The private keys stay in the Keychain and are never
  synced.
- **Identity ID** = first 16 bytes of `SHA-256(signing public key)`. The wire
  uses the first 8 bytes as the **sender ID**.
- You add a contact in person with the **optical handshake** (PROTOCOL.md
  §12): each phone shows an animated code that the other's front camera reads,
  both exchange signed **contact cards**, and the contact is verified once both
  phones confirm. Or you open their `nxtptt://contact/…` (or `eptt://`) link,
  which adds them as unverified. The card is signed and holds a name, both
  public keys, push tokens and network candidates. There is no directory, by
  design. QR codes are used only for talk-group join codes and the push key.
- Safety number: both users can compare a short fingerprint of their two keys;
  the handshake shows it as a 6-digit code on both phones.
- Once two devices on the current build are in contact they run a hybrid
  ML-KEM-1024 + X25519 key exchange (PROTOCOL.md §5.3), rekeyed daily while
  the app is open. Until that link is up, a contact on an older build is
  spoken to in protocol 1 and shown with an "OLDER APP" badge; after it, the
  app uses protocol 2 for good (PROTOCOL.md §10.1).

## Channels

| Kind | Key | Channel ID |
| --- | --- | --- |
| **Direct** (1:1, Nextel "private call") | HKDF over the X25519 static-static shared secret (epoch 0), then the daily hybrid ML-KEM-1024 + X25519 session ratchet (PROTOCOL.md §5.3) | Derived from both identity IDs, so both sides compute the same ID without talking |
| **Talk group** | Random 32-byte key made by the group's creator, versioned by an **epoch** | Random 16 bytes |

The creator sends a group invite over each member's direct channel. The invite
carries the key, the epoch and every member's signed contact card, so all
members can reach each other directly. Removing a member means a new epoch and
a fresh key sent to the remaining members.

Talk groups are a **full mesh**: the talker sends every frame to each member.
At about 20 kbps of Opus per listener this suits groups of up to about 10 on
cellular. Larger groups need relaying by members (future work).

### One PushToTalk channel, many talk groups

Apple's PushToTalk framework allows only **one joined system channel** per app.
NXTPTT joins a single system channel ("NXTPTT") and multiplexes its own logical
channels over it. The Lock Screen descriptor shows the selected channel. When
a wake arrives for a different talk group, the app reports that group's name
as the active remote participant. This is how Nextel-style **scan** of several
groups works.

## Talking (a "burst")

1. **Press.** `FloorControl` checks the channel. If someone else is talking,
   you get a busy "bonk" and nothing is sent. Otherwise the app asks
   PushToTalk to begin transmitting. iOS activates the audio session and the
   app plays the talk-permit chirp.
2. **Wake.** For each listener not heard from in the last 20 s, the app
   sends a `pushtotalk` APNs push holding an encrypted **WAKE** packet (talker
   name, burst ID, the talker's network candidates).
3. **Stream.** The mic is encoded as mono Opus in 20 ms frames, three frames
   per packet (60 ms). Each packet is encrypted and sent over UDP to
   every connected listener.
4. **Late joiners.** The talker keeps every frame of the current burst.
   When a woken listener connects mid-burst, it first gets the backlog, then
   the live frames. It hears the whole transmission, time-shifted by the
   wake latency. Nothing is clipped.
5. **Release.** A BURST_END packet goes out, and listeners hear the
   end-of-transmission chirp.

### Collisions without an arbiter

Nextel's network granted the floor. Here each phone decides on its own using
the same rule, so everyone reaches the same answer: when two BURST_STARTs
overlap on a channel, the earlier timestamp wins (ties go to the lower sender
ID). The loser stops, hears a bonk and starts receiving. See
`FloorControl.swift` and PROTOCOL.md §7.

## Networking without a server

`UDPTransport` (Network.framework) runs one UDP listener and gathers
**candidates**, meaning addresses where it can be reached:

| Path | Works for | Notes |
| --- | --- | --- |
| **Bonjour + AWDL** (`includePeerToPeer`) | Nearby iPhones with no Wi-Fi or cell service at all | Like the old Nextel Direct Talk. Discovery is automatic. |
| **Bluetooth / MultipeerConnectivity** (`NearbyTransport`) | Nearby iPhones and iPads, including with Wi-Fi switched off | iOS picks Bluetooth, peer-to-peer Wi-Fi or the LAN. The session is unencrypted on purpose, because every packet is already sealed end to end. |
| **Same LAN** (Bonjour/mDNS) | Any devices on one Wi-Fi network | Works cross-platform, Android included |
| **IPv6 global addresses** | Most US and EU carriers hand out IPv6 | Carrier firewalls often drop unsolicited inbound traffic, so both sides send (hole punching) |
| **Public IPv4 via STUN** | Both sides behind NAT | Asks public STUN servers (Google's and Cloudflare's) for the public mapping. STUN only reflects your address, it is not a relay. Fails on symmetric or carrier-grade NAT. |
| **Overlay networks** (Tailscale, ZeroTier, WireGuard) | Everything, including strict NATs | Add a static candidate to your contact card. The overlay handles NAT for you. |

**Signaling travels through APNs.** The WAKE push carries the talker's
candidates. The woken listener sends HELLO packets to those candidates and,
at the same time, sends the talker a background APNs push with its own
candidates (a **wake-ack**). The talker then sends HELLOs back. Both sides
sending at once opens NAT and firewall pinholes.

**When no direct path exists** (both sides behind symmetric or carrier-grade
NAT, no IPv6, no overlay), NXTPTT falls back to the **iCloud relay**:

- **Upload:** when the talker releases, any member who never connected gets
  the burst, still sealed, left in the app's CloudKit public database
  (PROTOCOL.md §11). Apple hosts that database. There's nothing to run, and
  Apple only sees ciphertext.
- **Unlinkable records:** each record is filed under a tag derived from the
  recipient's secret mailbox, and the tag changes every day, so records can't
  be linked to a person.
- **Delivery:** a CloudKit subscription notifies the recipient. This works
  even for people with no APNs push key. The recipient plays relayed bursts
  in order and deletes them. Anything left over expires after 24 h.
- **Trade-off:** this is store-and-forward rather than live. A relayed
  transmission arrives a few seconds after the talker releases.

The **Activity** tab shows which route each transmission took.

## Audio

- The PushToTalk framework owns the audio session: the app starts and stops
  `AVAudioEngine` only in the `didActivate` and `didDeactivate` callbacks.
- Opus through `AVAudioConverter` (`kAudioFormatOpus`): mono, 20 ms frames,
  about 24 kbps. The encoder runs at 48 kHz, and BURST_START announces the
  rate, so receivers follow whatever the sender uses. If a device has no Opus
  encoder, the app falls back to 16 kHz PCM. The codec sits behind the
  `VoiceEncoder`/`VoiceDecoder` protocols, so libopus can replace it.
- `JitterBuffer` targets a playout delay of about 80 ms. It reorders frames,
  drops duplicates and signals gaps for packet-loss concealment (currently
  silence).
- The chirp sounds are synthesized at run time; no audio assets ship with the app.
  - **Chirp:** built from its published iDEN spec, a tone at 1800 Hz (or the
    911 Hz variant) played 24 ms on, 24 off, 24 on, 24 off, 48 on. It plays
    when you get the floor and when a call comes in.
  - **Bonk:** played when the channel is busy or you lose a collision.
  - **Call alert:** a run of chirps.
  - **Roger beep:** optional and off by default, because Nextel had none.
  - **Your own recordings:** users can import a file for any sound in
    Settings → Chirp sounds.

## Apple Watch

The PushToTalk framework does not exist on watchOS, so the watch works in two
modes and switches between them automatically.

**iPhone in range: remote.** The watch is a hold-to-talk button and
microphone for the phone. It streams 16 kHz PCM over WatchConnectivity, and
the phone does the live networking. The watch shows who is talking, plays a
haptic, and can optionally play received audio.

**iPhone out of range: standalone.** This needs a cellular watch or known
Wi-Fi.
- **Shared identity:** the iPhone mirrors its identity, prekeys, contacts,
  groups, relay mailbox and push key to the paired watch over WatchConnectivity,
  which the OS encrypts between a user's own paired devices. The watch stores
  them in its Keychain. Friends need to do nothing: the watch *is* you.
- **Sending:** the watch records, seals the burst exactly as the phone would
  (fresh burst key, envelopes to every member's prekey), leaves it in the
  iCloud relay for each member, and sends a push to wake their phones.
- **Receiving:** an iCloud notification tells the watch a message is waiting.
  It fetches the burst, opens it, decodes it and plays it.
- **Store-and-forward:** it isn't live. Recipients hear the message a few
  seconds after you release. Without Opus on the watch, transmissions are
  capped at 25 s to fit the relay's size limit.
- **Opt out:** turn off **Settings → Standalone watch** on the iPhone.

## Android and Wear OS (future)

- **Protocol:** implement PROTOCOL.md (version 2) in Kotlin, with libraries for
  AES-256-GCM, HKDF-SHA-384, X25519, Ed25519 and ML-KEM-1024, and pass
  `tools/reference`'s vectors.
- **Background:** Android allows a foreground service (type `microphone` /
  `connectedDevice`) with a persistent notification, so an Android device
  can stay online without any push service.
- **Waking iPhones from Android:** the same bundled APNs key signs the pushes.
- **Waking Android from iPhone:** an Android device that is always online
  needs no wake. If you want one anyway, UnifiedPush (with a self-chosen
  distributor) is the serverless-friendly option. FCM would need a server
  credential.
- **Nearby:** Wi-Fi Aware (NAN) is shared by Android 8+ and iOS 26+ and is
  the path to cross-platform nearby links without an access point.
- **Wear OS:** mirrors the watch app, using the Wearable Data Layer
  `ChannelClient` for audio.

## Security summary

The full threat model, key hierarchy and limits are in [SECURITY.md](SECURITY.md);
this table is the short version for protocol 2.

| Property | Protocol 2 | Notes |
| --- | --- | --- |
| Confidentiality and integrity of voice and control | ✅ AES-256-GCM, keys from HKDF-SHA-384 | Header is encrypted too (packet shield, PROTOCOL.md §6.6) |
| Post-quantum key exchange | ✅ Hybrid ML-KEM-1024 + X25519 per contact, rekeyed daily while the app is open | PROTOCOL.md §5.3. Until it is up, a contact on an older build is spoken to in protocol 1 ("OLDER APP") |
| Fresh session keys | ✅ A random key per burst, sealed to each recipient's one-time prekey plus the session secret | PROTOCOL.md §6.2 |
| Forward secrecy | ✅ One-time prekeys are deleted once used; signed prekeys rotate and old ones are deleted; daily epochs expire after 24 h | Once deleted, recorded or relayed audio can't be decrypted even with every key on the device. Group invites are sealed the same way. SECURITY.md §4.1 |
| Talker authentication | ✅ BURST_START is Ed25519-signed and covers the ephemeral key and every envelope; group packets carry Ed25519 sender signatures | Frames inside a burst are authenticated by the burst key, which every recipient of that burst holds |
| Replay protection | ✅ Timestamps, a message ID cache, frame indexes per burst | Relayed bursts accept timestamps up to 24 h old |
| Relay privacy | ✅ Only sealed packets; tags rotate daily; records deleted after delivery or 24 h | Apple and the developer see that a record exists, its size and time and an opaque account id, never the content |
| Metadata privacy | ◐ Headers encrypted and padded to a few fixed sizes; constant-bitrate Opus | Apple sees push timing, the sender's IP and the recipient's token. The network sees IPs, timing and packet counts. SECURITY.md §4.4 |
| Independent audit | ✗ Not yet | SECURITY.md §7 says how to report issues |

## Roadmap

1. **Shipped (protocol 2, current release):** core protocol and crypto with
   vectors; hybrid post-quantum key exchange; forward secrecy; iPhone and iPad
   app with direct channels and talk groups; optical handshake and link pairing;
   group join codes; group rekey on member removal; block and report; nearby
   (AWDL, Bluetooth), LAN and IPv6/STUN transport; PushToTalk with direct APNs
   wake; iCloud relay fallback; transfer history; watch (remote and standalone);
   TestFlight and ad-hoc release pipelines.
2. **Next:** Opus packet-loss concealment.
3. **Later:** Android and Wear OS port. Android can use the same CloudKit
   relay through CloudKit JS web services, or an equivalent shared store.
   Member relaying for large groups.
