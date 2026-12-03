# NXTPTT Privacy Policy

_Last updated: 8 November 2026_

NXTPTT is a push-to-talk walkie-talkie for iPhone, iPad and Apple Watch. It is built so
that the developer never receives your voice, your messages or information about you.
This page says what the app does with data, in plain terms. The technical detail is in
[SECURITY.md](SECURITY.md) and [PROTOCOL.md](PROTOCOL.md).

## Who is responsible

NXTPTT is made by an individual developer, Coral-coder. For anything about this policy
or your data, write to Coral-coder@proton.me. The source code is public at
https://github.com/Coral-coder/ePTT.

## What we collect

Nothing. NXTPTT has no accounts, no sign-up, no analytics, no crash reporting, no
advertising, and no servers run by the developer. The app never sends anything to us.

Two Apple services carry encrypted data on your behalf. We explain what each one can and
cannot see.

**iCloud relay.** If someone you talk to can't be reached directly, the encrypted
transmission is stored as a record in NXTPTT's public iCloud (CloudKit) database, under
an inbox name that is different for every contact and changes every day. The record is
deleted after it is played, and in any case after 24 hours. The content is encrypted on
your device with keys that only the recipient's devices hold, so neither the developer nor
Apple can read it, and the inbox name can't be linked to a person without a secret that
only you and that contact share. What is visible: that a record exists, its size, when it
was written and fetched, the iCloud account that wrote or fetched it (as an opaque
identifier) and the connecting IP address. Apple holds this under its own privacy policy.
The developer can see the same record list in the CloudKit console and does not look
at or keep it. The relay requires being signed in to iCloud and can be
turned off in Settings (**iCloud relay fallback**).

**Apple Push Notifications.** A push wakes the recipient's phone so a live transmission
can play while it is locked, and silent pushes carry key-exchange messages. Pushes are
sent directly from the talker's phone with a push key that is built into the app; it can
only send pushes, never read or forge audio. Apple sees the sending phone's IP address,
the recipient's push token, the push type, size and time. The payload is ciphertext.

## Address lookup (STUN)

To find a direct route over the internet, the app asks public STUN servers run by Google
(`stun.l.google.com`) and Cloudflare (`stun.cloudflare.com`) what your public address
looks like. Those services see your IP address for that request, under their own privacy
policies. No audio or names are sent. Turn it off in Settings › Network (**Discover
public address (STUN)**); the app then relies on local connections, Bluetooth and the
relay.

## What your contacts receive

Pairing exchanges a signed contact card. Your contacts' devices receive and keep:

- the name you entered,
- your public keys and the prekeys used to seal messages to you,
- your network addresses (local and public) and your push tokens,
- your relay inbox name,
- status flags: whether you are on Do Not Disturb and whether your app has gone to the
  background.

Members of a talk group receive each other's cards, so everyone in a group can reach
everyone else. Each side of a direct connection also learns the other's IP address.
This information goes only to the people you pair with and the groups you join; there
is no directory.

## What stays on your device, and for how long

- **Identity and keys** live in the Keychain, marked this-device-only: they are never
  synced to iCloud Keychain and are not included in backups.
- **The app's state** (contacts, groups, sessions) is excluded from iCloud and computer
  backups. A new phone means pairing again.
- **Microphone** audio is captured only while you hold the talk button. **Camera** images
  from the optical handshake and group codes are processed on the device and never stored.
- **Received audio** is decrypted only to play it. A lock-screen notification sound has to
  exist as plain audio on disk; it is deleted 10 minutes after it arrives. A message the
  talker allowed to be replayed is kept for one hour. A message held by Do Not Disturb is
  kept until it is played, at most a day. Settings › Privacy › **Erase received audio now**
  deletes all of these at once. None of them is included in iCloud or computer backups.
- **Screen.** The app covers its screen in the app switcher and while the screen is
  recorded or mirrored.
- **Apple Watch.** With **Standalone watch** on (the default), the app copies your
  identity, contacts and keys to your paired watch over the encrypted watch link, so the
  watch can talk through the relay when the phone isn't nearby. Turning it off tells the
  watch to delete everything it holds.
- **Notification extension.** To play relayed messages while the app is suspended, the
  notification extension reads a snapshot of the same keys from a Keychain group shared
  with the app. The snapshot stays on your device.

## Encryption

Voice, call-alert text and group keys are end-to-end encrypted with AES-256-GCM. Every
transmission uses a fresh random key sealed to each recipient, using a one-time key that
the recipient deletes after use, so a device taken later can't open past messages. Pairs of
devices also keep a session secret from a hybrid post-quantum key exchange (ML-KEM-1024
together with X25519, derived with HKDF-SHA-384) that is renewed daily while the app is
open. Identities and signatures are Ed25519. Packet headers are encrypted and padded, and
audio is sent at a constant bitrate, so the network sees who is talking to whom but not
what kind of packet is passing or how long each word is.

Two honest limits:

- A contact still on an older build is marked **OLDER APP**. Until their post-quantum link
  is up, the app speaks the older protocol to them: still end-to-end encrypted and
  forward-secret, but without the post-quantum layer, hidden headers or padding. Once the
  new link is established, the app never goes back.
- The protocol and the code have had **no independent security audit**.

## Blocking and reporting

**Block**, on a contact's page or on a join request, is permanent: everything from that
person is dropped on every path (live, push and relay), they are removed from groups you
share with a new group key on your side, and they cannot add you again by link or group
invite. Settings › **Blocked people** lists them and has **Unblock**.

**Report** blocks the person and offers to send an email to Coral-coder@proton.me with
their safety number. Because the app keeps no record of messages and the developer cannot
identify users, blocking is what stops them; the report helps us understand what is
happening but we cannot act on an account, since there are none.

## Children

NXTPTT is not directed at children under 13 and does not knowingly collect information
from anyone.

## Your choices

- **Block** or **Report** a person; **Remove contact** to stop talking to someone.
- **Leave group** at any time. Invites to that group are refused until you scan its code
  again.
- **Reset secure link** on a contact's page starts a fresh key exchange with them.
- Settings › Privacy › **Erase received audio now** deletes decoded audio on this device.
- Turn off **iCloud relay fallback**, **Discover public address (STUN)** or **Standalone
  watch** in Settings.
- Delete the app. That removes its files on the device. Apple does not document whether
  an app's Keychain entries are removed with it, so treat the identity as something that
  may survive until the device is erased. If you want the watch's copy gone, turn off
  Standalone watch first. Records left in the relay expire within 24 hours. Your contacts
  keep the card you gave them until they remove you.

## Changes

If this policy changes, the new text is posted here with a new date.

## Contact

Coral-coder@proton.me
