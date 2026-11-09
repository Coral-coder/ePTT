# NXTPTT

NXTPTT is the app's name (bundle ID `com.lightwave.chirp`); the repository is still called ePTT.

Nextel-style push-to-talk for iPhone, iPad and Apple Watch, with **no server**.
iOS 26 / watchOS 26.

- **Pair in person or by link.** Each device makes its own cryptographic
  identity. Two phones pair with an optical handshake (each shows an animated
  code, the other's front camera reads it; both exchange signed contact cards
  and show the same 6-digit safety code), or by sharing an `nxtptt://contact/…`
  link, which stays unverified until safety numbers are compared.
- **Direct calls and talk groups**, end-to-end encrypted (AES-256-GCM,
  HKDF-SHA-384, Ed25519, X25519, with a hybrid ML-KEM-1024 + X25519
  post-quantum key exchange rekeyed daily).
- **Fresh keys for every transmission, with forward secrecy.** Every
  transmission gets a random key sealed to each recipient's one-time prekey
  plus the session secret, so recorded traffic stays unreadable later. Packet
  headers are encrypted and padded. Also authenticated encryption and replay
  protection. No independent audit yet; see
  [docs/SECURITY.md](docs/SECURITY.md).
- **Picks the best route automatically:**
  - nearby over Bluetooth or peer-to-peer Wi-Fi, with no network at all
  - the same Wi-Fi
  - direct over the internet, via IPv6 or STUN hole punching
  - your overlay VPN
  - an **encrypted iCloud relay** as a fallback
- **Activity tab** showing which route each transmission took.
- **Background receive** through Apple's Push to Talk framework. The talker's
  phone wakes listeners by sending the push to Apple directly, and iCloud
  notifications cover relayed messages.
- **Nextel feel:** a talk-permit chirp, a busy bonk, call alerts, scanning of
  several groups, and a 60-second transmit timeout.
- **iPhone, iPad and Apple Watch.** The watch works as a remote when the phone
  is near, and standalone through the relay when it isn't.
- **Open wire protocol** with test vectors, ready for an Android and Wear OS
  port.

No server of your own, and no subscription: everything runs on the phones
plus Apple's infrastructure (push notifications and iCloud).

| Doc | What's in it |
| --- | --- |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Design, iOS background constraints, security model, roadmap |
| [docs/PROTOCOL.md](docs/PROTOCOL.md) | Byte-level wire protocol, version 2 (with the protocol-1 fallback for contacts on older builds) |
| [docs/SECURITY.md](docs/SECURITY.md) | Threat model, key hierarchy, what each mechanism gives and its limits |
| [docs/SETUP.md](docs/SETUP.md) | Apple Developer setup, push key, TestFlight, export compliance, ad-hoc distribution via GitHub Pages |
| [docs/PRIVACY.md](docs/PRIVACY.md), [docs/SUPPORT.md](docs/SUPPORT.md) | Privacy policy and user support |

## Layout

```
Packages/EPTTCore/   Platform-neutral protocol, crypto and state machines (also builds on Linux)
App/iOS/             iPhone app: engine, PushToTalk, audio, UDP transport, SwiftUI
App/Watch/           Apple Watch app
App/Shared/          Phone ↔ watch message keys
tools/reference/     Python reference implementation that generates the test vectors
tools/release/       Ad-hoc install page templates
project.yml          XcodeGen project definition
```

## Build

Open **`NXTPTT.xcodeproj`** in Xcode 26 or later. Then:

1. Select the **NXTPTT** target, open *Signing & Capabilities* and pick your
   team. Do the same for **NXTPTTWatch**.
2. To make that permanent, and to set your own bundle ID, copy
   `Config/Secrets.example.xcconfig` to `Config/Secrets.xcconfig` and fill it in.
3. Choose your iPhone and press **Run**.

The project is generated from `project.yml` by CI and committed. Edit
`project.yml`, not the `.xcodeproj`. To regenerate it locally, run
`brew install xcodegen && xcodegen`.

Core tests run anywhere Swift runs: `swift test --package-path Packages/EPTTCore`.
The protocol vectors are checked with
`python3 tools/reference/eptt_ref.py --check Packages/EPTTCore/Tests/EPTTCoreTests/Fixtures/vectors.json`.

## Status

The core protocol (version 2) is unit-tested and pinned to the reference
vectors, and the apps are in TestFlight. Contacts still on an older build are
spoken to in protocol 1 ("OLDER APP" badge) until their post-quantum link is
up; see docs/PROTOCOL.md §10. The cryptography has not been independently
audited. Report security issues to Coral-coder@proton.me.
