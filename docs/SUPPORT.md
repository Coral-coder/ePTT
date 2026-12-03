# NXTPTT Support

NXTPTT is a push-to-talk walkie-talkie for iPhone, iPad and Apple Watch: hold to talk,
let go to listen. There are no accounts. Everything is end-to-end encrypted.

Email: Coral-coder@proton.me. Please include your device model and iOS version.

Privacy policy: https://coral-coder.github.io/ePTT/PRIVACY

## Getting started

1. Open NXTPTT and enter the name others will see.
2. Add a contact. On **Contacts**, tap **+**:
   - **Optical handshake** (the "Orbit code"): both of you choose it, then hold the phones
     screen to screen, tops together, about 15–20 cm apart. Each screen shows an animated
     code that the other phone's front camera reads. When both phones show the same
     six-digit safety code and both of you confirm, the contact is **verified**.
   - **Share my link** when you aren't together: send your `nxtptt://contact/…` link by any
     messaging app. A contact added by link is **unverified** until you compare safety
     numbers on the contact page in person or over a call you trust.
3. On **Talk**, hold the orb and speak. Let go to listen.

## Talk groups

**Channels → +** (or **Contacts → + → New talk group**) creates a group. To invite people,
open the group and tap the QR button: the code works for 24 hours. They scan it with
**Contacts → + → Join a group**, your phone shows their request, and you tap **LET THEM
IN** (or block them). Nobody joins without the inviter's approval.

Any member can rename the group or remove another member; a removal rekeys the group at
once. **Leave group** is in the group's menu.

## Common questions

**They don't hear me when their phone is locked.** The push key that wakes phones is built
into the app, so no setup is needed, but a few things have to be true on their side:
notifications allowed for NXTPTT (iOS Settings → Notifications), signed in to iCloud, and
a network connection. If a live connection can't be made, your transmission goes through
the encrypted iCloud relay and arrives as a notification whose sound is your message
(the first 30 seconds; tapping it plays the rest). If they are on **Do Not Disturb** in
NXTPTT, your messages are held until it ends unless they let you break through. If their
Talk screen says **USING APPLE WATCH**, messages are going to their watch; **USE IPHONE**
takes them back.

**The orb says "Securing the link".** The first time you talk to a new contact, the two
phones complete a post-quantum key exchange. Nothing is sent until it finishes, usually
within seconds while both apps are open. Once it is done the contact page shows
**Link: Post-quantum** and the orb shows a small padlock. The link is renewed daily while
the app is open.

**A contact shows an OLDER APP badge.** They are running a build that speaks the older
protocol. You can still talk, with the older protocol's encryption, until they update;
the app then switches to the new link and never goes back. Ask them to update.

**Reset secure link.** On a contact's page. Use it if messages between you stop
decrypting, for example after one of you reinstalled the app. It throws away the shared
session and starts a new key exchange. The other person sees a message that you reset
the secure link.

**Do Not Disturb.** Tap the moon on **Talk** to hold incoming messages for an hour, until
a time, or until you turn it off. Held messages play when it ends. A contact you
let **break through** still reaches you.

**Replay.** The talker decides: the replay toggle on **Talk** marks what you send as
replayable. Recipients can replay only the last message they received, for one hour. A
grey replay button means the talker didn't allow it or the hour is up.

**The group code expired.** Codes work for 24 hours. Open the group and tap the QR button
for a fresh one.

**I left a group and can't get back in.** Leaving is remembered: invites to that group
are refused until you scan the group's code again.

**New phone, or restored from backup, and my contacts are gone.** Keys are made on each
device and are never backed up or synced, on purpose. A new phone means pairing again,
and your contacts need to add the new you. The old phone's contacts can't be moved over.

**Messages arrive late.** When a direct connection isn't possible, messages go through the
iCloud relay, which depends on iCloud and network conditions. Being signed in to iCloud
and allowing notifications helps. **Settings › Status** shows the state of voice message
alerts and when the last iCloud alert arrived.

**The optical handshake doesn't finish.** Hold the phones tops together about 15–20 cm
apart, tilt a little if there's glare, and keep them still until both show the same
six-digit code. Both front cameras need to see the other screen.

**Which iOS?** NXTPTT needs iOS 26, iPadOS 26 or watchOS 26.

**Battery.** NXTPTT has to stay reachable in the background to receive live calls, so it
uses some power while it is open and shortly after. It is woken by push notifications.
Leave Background App Refresh on for NXTPTT: iOS uses that setting to decide whether to
deliver the silent pushes that carry the key exchange and relay notices.

**Apple Watch.** Settings › Apple Watch: **Play received audio on watch** plays what the
phone receives on your wrist; **Standalone watch** (on by default) copies your identity
and keys to the watch so it can talk through the relay without the phone. Turning it off
wipes the watch's copy.

## Blocking and reporting

**Block** is on every contact's page and on each join request (long-press the request, or
tap **Block them** on its screen). It holds until you unblock: nothing from that person
reaches you on any path (live, push or relay), they are removed from groups you share on
your side, and they can't add you again by link, group invite or group code. They aren't
told, and messages of theirs held under Do Not Disturb are deleted. **Settings › Blocked
people** lists them and has **Unblock**. One thing blocking can't stop: a blocked person
who still has your phone's push token (until iOS issues a new one) or your relay inbox
name can make your phone show a notification with fixed words and nothing of theirs in it
("Open NXTPTT to see what's new", or, while one of your group codes is live, that someone
may have scanned it). Nothing they say gets through.

**Report** (next to Block) blocks the person and opens an email to Coral-coder@proton.me
with their safety number filled in. NXTPTT keeps no record of what anyone said and the
developer cannot identify users, so blocking is what stops them. The report tells us
about patterns of abuse and problems with the app.

**Settings › Help** has links to this page, the privacy policy and **Report a problem**,
which opens an email to us.
