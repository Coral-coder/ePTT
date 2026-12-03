# App Store listing: NXTPTT

Copy each field into App Store Connect as-is. Character limits are Apple's; every value
below fits. The version is **1.0.1**: it is the version TestFlight already has, and the App
Store submission is simply the next 1.0.1 build the TestFlight workflow uploads from `main`.

## App information (App Store Connect → your app → App Information)

| Field | Value |
| --- | --- |
| Name (30) | `NXTPTT: Push to Talk` |
| Subtitle (30) | `Encrypted walkie-talkie` |
| Primary category | Social Networking |
| Secondary category | Utilities |
| Content rights | "No, it does not contain, show, or access third-party content" |
| Bundle ID | `com.lightwave.chirp` (already set by the TestFlight uploads) |
| App Encryption Documentation | see "Export compliance" below |

If the name is taken, try in this order: `NXTPTT – Walkie Talkie`, `NXTPTT Push-to-Talk`,
`NXTPTT Radio`.

## Version page (App Store → iOS App → 1.0.1 Prepare for Submission)

If the page heading says **1.0** instead, edit the version field at the top of the page and
make it `1.0.1`; it has to match the build.

### Promotional text (170, can be changed any time without review)

```
Hold to talk, let go to listen. Private channels and talk groups, end-to-end encrypted, with no accounts, no phone numbers and no servers of ours in the middle.
```

### Description (4000)

```
NXTPTT brings back push to talk: hold the orb, speak, and your people hear you live, with the chirp. No calls to answer, no voice notes to open.

HOLD TO TALK
• Talk live, one to one or to a whole group.
• Hear them the moment they key up, even with your phone locked, thanks to iOS Push to Talk.
• Call alerts: page someone with the classic four beeps when they aren't listening.
• Works on your Apple Watch too.

TALK GROUPS
• Make a group for your crew, family or team.
• Scan several groups at once, or mute the ones you don't need right now.
• Invite people with a QR code, and let each one in yourself. The group key is never in the code: each member's key is sealed to their own device.
• See who spoke recently in each group.

PRIVATE BY DESIGN
• End-to-end encrypted with AES-256-GCM. Every transmission uses a fresh key.
• Post-quantum key exchange: ML-KEM-1024 together with X25519, renewed daily. A padlock on the orb shows when the link is post-quantum.
• No accounts, no phone numbers, no sign-up.
• Connects directly: nearby over peer-to-peer Wi-Fi and Bluetooth, or across the internet phone to phone.
• If someone can't be reached, the message waits for them encrypted in iCloud and is deleted after pickup or within a day.
• Optical handshake: hold two phones screen to screen. Each shows an animated code and reads the other's with its camera, so both swap keys at once and show the same safety code. Or send a link.
• Block anyone, for good: nothing from them reaches you on any path.

YOUR MESSAGES, YOUR CALL
• Choose whether the people you talk to may replay your message. Replays are limited to the last message and expire after an hour.
• See how each transmission was delivered: nearby, Wi-Fi, internet or iCloud relay.

NXTPTT has no ads, no tracking and no analytics.
```

### Keywords (100, comma-separated, no spaces after commas)

```
walkie,talkie,ptt,radio,group,voice,encrypted,private,chirp,crew,two-way,family,post-quantum,secure
```

### Support URL / Marketing URL / Privacy Policy URL

| Field | Value |
| --- | --- |
| Support URL | `https://coral-coder.github.io/ePTT/SUPPORT` |
| Marketing URL | optional; leave blank or use the public source, `https://github.com/Coral-coder/ePTT` |
| Privacy Policy URL (App Privacy page) | `https://coral-coder.github.io/ePTT/PRIVACY` |

Both pages come from `docs/SUPPORT.md` and `docs/PRIVACY.md` via GitHub Pages; see
`SUBMISSION_GUIDE.md`, step 2.

### Copyright

```
2026 Coral-coder
```

### What's New

Not shown for the first App Store version, so nothing to fill in. (What's New appears when a
later version is submitted; that is a decision for later.)

## Screenshots

| Slot in App Store Connect | Files |
| --- | --- |
| iPhone 6.9" Display | `iphone-6.9/1-talk.png` … `6-orbit.png` (1320 × 2868) |
| iPhone 6.3" Display | `iphone-6.3/1-talk.png` … `6-orbit.png` (1206 × 2622) |
| iPad 13" Display | `ipad-13/1-talk.png` … `5-orbit.png` (2064 × 2752) |
| Apple Watch | `watch/1-idle.png`, `watch/2-rx.png` (416 × 496) |

App Store Connect requires both iPhone sets (6.9" and 6.3") and the 13" iPad set; it scales
them for the other sizes. One Apple Watch size is enough. All files are PNG without an alpha
channel. Upload in the numbered order: the first three show up in search results.

What they show: 1 the talk screen with the quantum lock on the orb, 2 receiving, 3 transmitting
(iPhone only), 4 channels, 5 a talk-group invite code, 6 the optical handshake (Orbit code).

To change a screenshot, edit `src/screens.html` and run `node src/render.mjs` from `src/`
(needs Node and Playwright; `node src/render.mjs 6.3` renders one set).

## App Review information (version page, bottom)

| Field | Value |
| --- | --- |
| Sign-in required | No (untick). There are no accounts and no demo login. |
| Contact | your first and last name, a phone number, and `Coral-coder@proton.me` |
| Notes | the text below |
| Attachment | optional: a short screen recording of two phones talking (strongly recommended) |

### Notes for the reviewer

```
NXTPTT is a push-to-talk walkie-talkie. There are no accounts, no sign-in and no demo login: the app works as soon as it is installed.

TESTING (two devices with NXTPTT installed: two iPhones, or an iPhone and an iPad)
1. On first launch, enter any name.
2. Pair them: on both devices open Contacts → + → Optical handshake and hold the screens together, tops touching, about 15–20 cm apart. Each phone shows an animated round code and reads the other's with its front camera. Wait until both show "Paired" and the same 6-digit safety code, then tap Done.
3. Go to Talk and wait for the padlock on the orb (a second or two) while the post-quantum link is set up.
4. Hold the orb on one device and speak; the other plays it live with a chirp. Lock the other device and talk again: it still plays, because the talker's phone sends a PushToTalk push that wakes it. The push key the app uses is built into the app, so this works between any two devices with no setup.
5. If a push is not delivered (for example no network on the receiving device), the message is left encrypted in the iCloud relay and plays as a notification when that device is back online; it needs iCloud sign-in on the receiving device.
6. Channels → + creates a talk group; the QR button on a group shows an invite code. Another device scans it (Contacts → + → Join a group), and the inviter approves the request ("LET THEM IN").

URL SCHEMES: nxtptt:// (and the older eptt://). A contact link (nxtptt://contact/...) adds a contact without pairing in person; a group link (nxtptt://join/...) asks to join a talk group. Both are only ever shared by users with each other.

BACKGROUND MODES
- push-to-talk: receive and play a live transmission through Apple's PushToTalk framework while the device is locked or the app is in the background.
- audio: play a transmission that is being received, and capture the microphone while the user holds the talk button.
- remote-notification: silent pushes carry the encrypted key exchange between contacts, and tell the app to fetch messages left in the iCloud relay when a device was unreachable.

NOTIFICATION SERVICE EXTENSION: a relayed message arrives as a notification. The extension decrypts it on the device and plays the first 30 seconds as the notification sound; tapping it opens the app for the rest.

PERMISSION PROMPTS (each appears when the feature is first used)
- Notifications: relayed messages and call alerts.
- Microphone: only while the talk button is held.
- Camera: the optical handshake and scanning talk-group codes; processed on the device, nothing is stored.
- Local network: direct talk with nearby devices on the same Wi-Fi.
- Bluetooth: direct talk with nearby devices when there is no network.

GUIDELINE 1.2 (user-generated content): all voice is live or short recorded audio exchanged only between people who paired with each other in person or by a link they chose to share, so there is no public content and content filtering does not apply. Users can Block a contact (contact page, and on a join-request screen): blocking is permanent and complete, every path (live, push, iCloud relay) from that person is dropped, they are removed from shared groups on the blocker's side, and they cannot re-add the blocker by link or group invite. Report blocks the person and offers to email the developer (Coral-coder@proton.me) with the reported person's safety number. The developer can be reached at the same address; the app keeps no record of messages and cannot identify users, so blocking is what stops abuse.

ENCRYPTION: end-to-end, standard algorithms (AES-256-GCM, HKDF-SHA-384, Ed25519, X25519, ML-KEM-1024). Protocol documentation is public at https://github.com/Coral-coder/ePTT (docs/PROTOCOL.md). Export compliance: the app declares that it uses non-exempt encryption; see the answers in App Information → App Encryption Documentation.

A screen recording of two phones using the app is attached.
```

## App Privacy (App Store Connect → App Privacy)

Answer **"No, we do not collect data from this app"** ("Data Not Collected"). Reasoning, in
case Apple asks:

- There are no accounts, analytics, advertising, crash reporting or tracking, and no servers
  run by the developer.
- Voice and messages are end-to-end encrypted between users' devices. When they pass through
  the iCloud relay or Apple Push Notifications, neither the developer nor Apple can read them.
- The relay is the developer's CloudKit public database. A relayed message is an encrypted
  record under an inbox name that changes daily; it is deleted after it is played, and in any
  case after 24 hours. The developer and Apple can see that a record exists, its size and time
  and an opaque account id, never the content and never who is talking to whom by name. This is
  storage on the user's behalf, not collection: nothing is read, kept or linked to the user.
- Contact details (name, public keys, network addresses, push tokens) go only to the people a
  user pairs with, never to the developer.
- To find a direct route between phones, the app asks STUN servers (Google, Cloudflare) for
  its public address. They see an IP address for that request only; nothing is stored for the
  developer or linked to the user.
- The same reasoning is in the privacy policy (`docs/PRIVACY.md`) and in the reviewer notes.

Privacy Policy URL: `https://coral-coder.github.io/ePTT/PRIVACY`.

## Age rating questionnaire

Answer honestly; for NXTPTT that is:

- Violence, sexual content, profanity, drugs, gambling, horror, medical: **None**
- Unrestricted web access: **No**
- Messaging and chat (users can communicate with each other): **Yes**
- User-generated content shared publicly: **No** (only with people you pair with)
- Shared location: **No**
- Dating: **No**
- Age assurance / parental controls: **No**
- Loot boxes, in-app purchases, contests: **No**

Apple computes the rating from the answers; it appears only after they are saved.

## Export compliance (App Information → App Encryption Documentation)

The app's `Info.plist` sets `ITSAppUsesNonExemptEncryption` to YES in all three targets, so the
questions appear once, on the App Information page, not on every build:

- Does your app use encryption? **Yes.**
- Does it qualify for an exemption? **No.** It implements its own end-to-end protocol; that is
  not one of Apple's exempt cases.
- Does it use proprietary or non-standard algorithms? **No.** Only standard algorithms:
  AES-256-GCM, HKDF-SHA-384, Ed25519, X25519 and ML-KEM-1024 (FIPS 203).
- Documentation: none to upload for this route; the US self-classification report is filed by
  the developer each year (below).

Outside App Store Connect: the developer files the US annual self-classification report (by
1 February, by email to BIS and NSA) and sends the BIS/NSA notification of the public source
URL, `https://github.com/Coral-coder/ePTT`. France may be left out of the first release until
the French declaration is done (see Pricing and availability).

## EU Digital Services Act

Business → Compliance: **non-trader** (a free hobby project, no income from the app). Nothing
else is published on the EU storefront.

## Pricing and availability

- Price: **Free** (USD 0.00, Tier 0)
- Availability: all countries, except France until the French encryption declaration is done.
- Distribution: Public on the App Store.
