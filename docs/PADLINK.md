# Padlink 1: a one-time pad for NXTPTT links, exchanged in person

Padlink lets two people who meet in person give their NXTPTT link a one-time pad: random bytes
the two phones make together and pass to each other from screen to camera.

- **A short text sealed with the pad** (up to 63 bytes) uses the one-time-pad cipher and a
  one-time authenticator. Reading or forging it takes a copy of the pad, not computing power.
- **The pad is also mixed into the link's keys**, the ones that protect voice. That removes their
  dependence on public-key mathematics (ML-KEM, X25519) and leaves them resting on AES-256 and
  SHA-2. Each start or restart of such a link consumes fresh pad and is authenticated with it.

What was asked of this design, a link no computer can ever break, exists here only for short
text. It cannot exist for voice: a second of speech needs 3 to 5 kB of pad, and two phone
cameras pass about 25 bytes a second. **Voice is not one-time-pad encrypted.**

All of it holds only if nobody else saw either screen during the exchange, the pad is as random
as §4 estimates, and neither phone is opened, by anyone or anything, while it holds pad. These
are physical and platform assumptions. They cannot be proved, and a failure is silent.

Nothing here is a new cipher. The one-time pad is Miller's (1882) and Vernam and Mauborgne's
(1917–1919); its secrecy is Shannon's theorem (1949); the authenticator is Wegman–Carter (1981)
in the form of Poly1305 (Bernstein 2005; RFC 8439). Mixing a pre-shared secret into a key
exchange is what WireGuard's preshared key and RFC 8784 do. What is new is the composition: two
phones making a pad together and passing it between their screens in both directions at once,
fixed roles for every pad byte, and one-time authentication of a post-quantum ratchet's restarts.
It has had no independent review.

For secrecy, pad is only ever XORed in or layered inside a protocol-2 mechanism, so a failure of
the pad leaves protocol 2's protection in place. For availability Padlink is strictly worse than
protocol 2: it refuses to fall back (§9). That is why it is something each pair turns on
deliberately.

All integers are big-endian. `‖` is concatenation. `v2(label)` is protocol 2's domain-separation
prefix (the bytes of `"NXTPTT/2 " + label`). An identity ID is the 16-byte ID of protocol 2,
compared as unsigned bytes; of two phones the one whose identity ID sorts lower is the **low**
phone, the other the **high** phone.

## 1. What is claimed, and what is not

**The adversary** may compute anything (a quantum computer, a practical algorithm from P = NP,
any future attack on a hardness assumption), records and alters everything on the network, and
may send D forgeries. It never has access to either phone, to a backup that contains pad, or to
a view of either screen during the exchange. Security against unbounded computation is called
information-theoretic. It is stronger than "safe if P = NP", and it says nothing about attacks on
the phones, on the pad's randomness or on the pad's secrecy.

**Assumptions.**

- **A1 (random).** Pad bytes are uniformly random. §4 says how they are made. The system
  generator's share is computational; against this adversary only the sensor estimate counts,
  on at least one of the two phones. *That estimate has not been measured on phones.* If it is
  wrong on both, pad text is still a stream cipher keyed by two phones' system generators:
  security no weaker than protocol 2, not nothing.
- **A2 (private).** Only the two phones ever learn the pad: nobody and nothing else has a line of
  sight to either screen during the exchange (each screen's glass reflects the other, so one
  vantage point can read both), and neither phone is compromised or has its storage read, ever.
  Pad at rest is protected by iOS data protection, which is itself computational; zeroing spent
  pad is logical erasure on flash storage. There is no way to detect that A2 failed.
- **A3 (once).** No pad byte is used twice, and none is ever used in two roles. §3 and §6 enforce
  this against crashes, lost messages, replays, and restored or reinstalled storage.

**Tier U: unconditional, given A1 to A3.**

- **C1 (text secrecy).** The bytes on the network for a pad-sealed text are statistically
  independent of the text, including its length. Exact against an adversary who only records
  (as close to exact as the pad is to uniform); against one who also sends D forgeries at that
  cell, except with probability D·ε. Still visible: that a pad text was sent, when, between whom,
  and which cell it used (so how much pad is left).
- **C2 (text authenticity).** A pad-sealed text the receiver shows as such was sealed by the other
  phone, with exactly that text and send time, for this channel and direction, and is shown at
  most once, except with probability D·ε. Suppression, and delay within the age limit, are not
  covered.

`ε = 8⌈L/16⌉ / 2^106` for MAC inputs of at most L bytes: Bernstein, "The Poly1305-AES
message-authentication code" (FSE 2005), Theorem 3.3, in the plain Wegman–Carter case of a fresh
uniform pad per message. D·ε < D·2^-99 for text.

**Tier S: under symmetric assumptions only** (HMAC/HKDF-SHA-384 keyed with a 256-bit secret;
AES-256-GCM), given A1 to A3:

- **C3 (pad-seeded link).** After a pad-mixed exchange (§7) the link's root has been XORed with 32
  pad bytes that are never used again: a pre-shared key in the usual sense, renewed with fresh
  pad at every restart. The keys of that epoch and of every later epoch reached from it are
  secret with no assumption on ML-KEM, X25519 or Ed25519, provided the session keys are not
  copied off the phone (§6.4).
- **C4 (link authenticity).** A phone with an established pad (§7.3) changes its session only in
  response to a pad-mixed exchange whose one-time tags verify, or to an ordinary rekey from an
  epoch that is already pad-seeded. In particular a restart from epoch 0 cannot be forged by
  forging a signature or breaking a static key: it needs a fresh link cell (the tag on it is a
  one-time MAC; D·ε < D·2^-96). An authentic offer its sender has given up on can still be
  delivered until a later link cell from that phone is accepted. Blocking is not covered.

**Not claimed.**

- **Voice, group traffic, and anything else not sealed with the pad** are AES-256-GCM as in
  protocol 2. The adversary above breaks them; nothing shorter than the traffic it protects can
  resist it (Shannon). Group traffic has C3 only where every pair of members is pad-seeded.
- Epoch 0 comes from the two static X25519 keys and is kept for restarts. Someone who breaks
  X25519 can read and forge what travels under it, so can see every restart offer's pad reference
  and tag, and can block or misdirect. It gets no pad and cannot make a restart verify.
- The text on the two phones themselves (keyboard, screen, anyone looking), lengths other than
  pad text, timing, who talks to whom, availability.
- Anything sent before the pad existed.

## 2. Building blocks

- **XOR** of equal-length byte strings.
- **Poly1305** (RFC 8439 §2.5) strictly as a one-time authenticator: `Poly1305(key, msg)`, key =
  32 pad bytes used for exactly one message; `key[0 ..< 16]` is r (clamped as in the RFC),
  `key[16 ..< 32]` is s. Implemented in the core package (CryptoKit does not expose it bare)
  with no key- or message-dependent branch, tested against RFC 8439 (§2.5.2, A.3) and OpenSSL.
  Verification compares in constant time, rejects wrong-length fields before computing anything,
  and **never accepts an all-zero key** (spent cells are zeroed, and Poly1305 with a zero key
  gives tag 0 for every message). MAC inputs are the full bytes, never a hash of them.
- **SHA-256 / SHA-512** for non-secret digests and entropy conditioning. No claim depends on
  their one-wayness or collision resistance; A1's conditioning treats SHA-512 as a randomness
  extractor (the standard heuristic for a fixed hash; SP 800-90B/C vetted conditioning).
- Everything else is protocol 2 unchanged.

## 3. The pad: blocks and cells

For one pair of phones the pad is a set of **blocks**, each identified by a 16-bit index.

- A block is 384 bytes. Bytes 0 ..< 192 are the **low half**, owned by the low phone; bytes
  192 ..< 384 the **high half**, owned by the high phone. A phone sends only with its own half
  and receives only with the other.
- Each half is two **cells** of 96 bytes: cell 0 at offset 0 of the half, cell 1 at offset 96.
- **The role of every pad byte is fixed by its position.** A block with an even index is a
  **link block**; one with an odd index is a **text block**.
  - Link cell: `mask (32) ‖ offer_key (32) ‖ accept_key (32)` (§7).
  - Text cell: `mac_key (32) ‖ stream (64)` (§8).
- A **pad reference** is 3 bytes: `block (u16) ‖ cell (u8, 0 or 1)`. It always names a cell in
  the *sender's* half. A receiver refuses a reference whose block kind does not match the message
  carrying it, whose cell index is not 0 or 1, whose block it does not hold, or whose cell it has
  marked spent.

Because roles are positional, a known plaintext reveals only stream bytes, and no valid
reference can make stream bytes serve as a key.

## 4. Making pad bytes

Each phone contributes 384 bytes per block; the block is the XOR of the two contributions (§5).
A contribution is `S XOR E`:

- `S` comes from the system generator, drawn when the contribution is made.
- `E` comes from an **entropy pool** that exists only while the pairing screen is open and never
  touches disk. Its state is 64 bytes, seeded from the system generator.

**Sources.** Everything is mixed; little is credited.

- *Camera.* Every frame the front camera delivers, before any frame is dropped as busy: the
  luma and chroma planes, the frame's timestamp and the time of the callback.
- *Motion.* Raw accelerometer and gyroscope samples at 100 Hz while the screen is up, each with
  its timestamp.
- Mixing: `state = SHA-512("NXTPTT pad mix" ‖ state ‖ source (u8: 1 camera, 2 motion) ‖ counter (u64) ‖ bytes)`.

**Credit** is a deliberately small, capped estimate, not a measurement. The check that goes with
it only shows that a sensor is live and noisy; it cannot tell noise from a moving picture.

- Camera: take luma on a grid of every 4th pixel of every 4th row. For horizontally adjacent
  grid samples `(a, b)` and the same pair `(a′, b′)` in the previous frame, the pair is eligible
  if all four values are within 24…232 inclusive, `|a−b| ≤ 4` and `|a′−b′| ≤ 4`, and
  `|a′−a| ≤ 4` and `|b′−b| ≤ 4`. `e = (a′−a) − (b′−b)`; `n` = eligible pairs; `f` = fraction
  with `e ≠ 0`. The frame is healthy if its grid differs from the previous one, `n ≥ 2000` and
  `0.02 ≤ f ≤ 0.90`. A healthy frame is credited `min(64, ⌊n · (−log2 max(f, 1−f)) / 32⌋)` bits.
- Motion: 3 bits per accelerometer-plus-gyroscope sample pair, only while every one of the six
  axes shows at least 8 distinct values among its last 50 samples.

**Release.** Credit saturates at 512 bits. An output is taken only when credit is 512, and sets
it to 0: `out = SHA-512("NXTPTT pad out" ‖ state ‖ output counter (u64))[0 ..< 32]`. So every 32
output bytes follow 512 newly credited bits mixed since the previous output. Outputs wait in a
buffer of at most 768 bytes; when it is full the pool keeps mixing and releases nothing. With no
credit there is no contribution and the exchange waits: a camera that delivers no frames, or
identical frames, and a phone lying still on a table, yield no pad.

**Status of A1.** The pad is never worse than the system generator, which no known quantum
attack breaks. It is information-theoretically random only if, on at least one phone, the
samples mixed between two outputs really contain 512 bits nobody outside the two phones can
predict. The figures above are engineering estimates chosen without measurements. Until raw
sensor data from each supported phone has been run through NIST's SP 800-90B estimators and the
results are recorded here, A1 is unvalidated. The pairing result panel shows the pool's numbers
(frames seen, frames healthy, typical `n` and `f`, credit per second, reason for the last stall)
so they can be read off real phones.

## 5. Exchanging the pad (optical)

The pad is exchanged over the same screen-to-camera channel as the pairing handshake
(PROTOCOL.md §12), right after the handshake completes, while the phones stay face to face. It
happens only if **both** people switched on "Also make a one-time pad" before raising the
phones, having been told what it gives and what it costs (§9). Pulling the phones apart ends it
and keeps every block both phones confirmed.

### 5.1 Frames

Orbit frames are unchanged in layout: `[kind:1 index:7][total][session][26 payload][CRC-16]`,
Reed–Solomon protected. Pad frames have `kind = 0` and `total = 200`, a value no contact card
can produce and that builds without Padlink refuse to parse: to them a pad frame is an
unreadable picture. The session byte of a pad frame is `0x4C` from the low phone and `0x48` from
the high phone; a phone reads pad frames only with the other's byte (its own is its reflection).
Pad frames are shown one every 0.25 s (a constant separate from the handshake's).

- **DATA** (`index` 0…15): payload = `round (u16) ‖ 24 bytes`: chunk `index` of the sender's
  contribution to block `round`. Chunk i is bytes `24i ..< 24i + 24` of the contribution.
- **STATUS** (`index` 16): payload =
  `round c (u16) ‖ have (u16) ‖ D(c) (8) ‖ D(c−1) (8) ‖ floor (u16) ‖ version (u8 = 1) ‖ zeros`.
  - `have`: bit i (value `1 << i`) set when the sender holds the peer's DATA chunk i of round c.
  - `D(r)`: zero unless the sender has **stored** block r (and for `D(c−1)` when c = 0). Then
    `SHA-256("NXTPTT pad block" ‖ card_low ‖ card_high ‖ r (u16) ‖ block r)[0 ..< 8]`, an
    all-zero result replaced by `00 00 00 00 00 00 00 01`. Computed once, when the block is
    stored. `card_low` and `card_high` are the two contact cards exactly as exchanged in this
    handshake (the low phone's first).
  - `floor`: the lowest block index the sender holds for this contact; its own `c` if none.
  - A STATUS whose version is not 1 or whose trailing bytes are not zero is ignored.

**Liveness.** A phone is *live* while it has read a pad frame from the peer within the last
second. DATA frames, and any non-zero `D`, are shown only while live. Otherwise the phone shows
a STATUS with zero digests (and, from its own handshake completion until the peer's first pad
frame, alternates it with the handshake ACK). So no pad byte is ever shown to a phone that has
not shown a pad frame itself, or to a room after the phones part.

**Taint.** If liveness is lost, the screen becomes captured or mirrored, a screenshot is taken,
the app stops being active or the view goes away: nothing is shown but the zero-digest STATUS,
and the round in progress is abandoned (`c` becomes c + 1; its chunks are discarded). Blocks
already stored stay valid. Nothing rendered from pad bytes is cached or outlives its round.

### 5.2 Rounds

1. `c` starts at the smallest even number above the highest block index in the pad store (0 if
   there is none), so every exchange begins with a link block. While the exchange lives `c` only
   grows; the exchange ends at 0xFFFF.
2. Show (while live): the DATA chunks of round c that the peer's last `have` for round c does
   not show (all of them if none was read since c changed), with a STATUS after every fourth
   frame. With nothing to send, or no contribution yet (entropy pool short), STATUS only.
3. Any pad frame naming a round q > c: set c = q, forget `mine` and `theirs` of the old round
   unless its block is stored, then handle the frame. A DATA frame for a round below c is ignored.
4. DATA(c, i): keep the chunk if the slot is empty. A different chunk for a filled slot: ignore
   it if block c is stored; otherwise clear `theirs[c]` and keep this chunk.
5. When all 16 of `theirs[c]` are held and `mine[c]` exists, and the two contributions differ:
   compute `block c = low phone's contribution XOR high phone's contribution` and store it
   (§6). An index that already exists is never written again. Only after the write succeeded is
   `D(c)` shown.
6. STATUS(q): blocks we hold with an index below the peer's `floor` are deleted (the peer no
   longer has them). Then, for r in {q, q−1}: if we hold block r and the frame's `D(r)` is not
   zero: equal to ours makes block r **send-usable** (stored); different makes round r dead
   (never send-usable), nothing else.
7. `c` becomes c + 1 when block c is stored and a peer STATUS has shown a non-zero `D(c)`.
8. A handshake card frame from the peer during the pad phase means the peer started over:
   discard the exchange and start the handshake again.

### 5.3 When a block may be used

- A phone **sends** with its half of block r only if r is send-usable for it: it read the peer's
  digest of a stored block equal to its own. So both hold the same block (up to a 2^-64 digest
  collision), and the peer's copy was on disk when it showed the digest.
- A phone **accepts** references into any block it holds.
- A block one side holds and the other never confirmed is dead weight, never a hazard.
- Nothing is stored when the screen closes: an unconfirmed round is dropped.

### 5.4 Rate, and what people are told

Simulated, per block: 6.4 s when 95% of shown frames are read, 6.8 s at 90%, 7.9 s at 80%, 11 s
at 60%, 14 s at 50%: 14 to 30 bytes per second to each side. Not yet timed on phones.

The target is four blocks (about 30 seconds): two link blocks and two text blocks, so four link
cells and four text cells for each side. The phones are screen to screen, so the cues are
haptic: the usual success buzz when paired; one light tick for each block that becomes
send-usable; three heavy ticks at the target (the exchange carries on); an error buzz if the
pool stalls for five seconds or the screen is captured. A sound stands in on devices without
haptics, with VoiceOver announcements. When the phones part, the code gives way to a result
panel: the safety code, how many blocks were made and what they are enough for, or why none were.

## 6. Keeping the pad

### 6.1 Where

On the phone only: one file per contact in a directory inside the app's own container that is
excluded from backups, protected until first unlock (so a pad offer that arrives while the
phone is locked can be answered, like the rest of the app). Not readable by the notification
extension; never sent to the Apple Watch.

A random 16-byte **install marker** is kept in a this-device-only Keychain item and copied into
every pad file. A pad file whose marker does not match is deleted before any use (the files were
copied from another device or an older install). Each contact record keeps a non-secret flag
"has a pad": flag set and no readable pad file means the pad was lost (reinstall, restore); the
contact then stays established (§7.3) and the app says the pad is no longer on this phone. A pad
file that exists but cannot be read is unavailable for that run: never treated as empty, never
overwritten, never used.

One serial owner (the engine's queue) holds the pads in memory and is the only code that reads
or writes them; the pairing screen hands blocks to it. Every write is atomic, flushed, and its
result checked: **if a write fails, nothing derived from the bytes leaves the phone.**

### 6.2 Cell states

Our half of a send-usable block, per cell: **fresh → reserved → spent** (link cells) or
**fresh → spent** (text cells). The peer's half, per cell: **fresh → spent**. Spent cells are
zeroed.

- **Sending text**: take the lowest fresh text cell of a send-usable block, seal (§8), zero the
  cell and mark it spent, write the pad file, and only then build and send the packet. A text
  is sealed once; the identical packet goes down every delivery path. A new tap is a new message
  and a new cell.
- **Offering with pad**: take the lowest fresh link cell *above every link cell this phone has
  taken before* (link cells are taken in increasing order of `(block, cell)`), mark it reserved
  for that offer ID, write the pad file, and only then send. The session's pending offer holds
  only `pad_ref` and `pad_tag`; the cell's bytes stay in the pad file until the accept verifies
  (then zeroed) or the offer is dropped (then zeroed and never issued again: its `offer_key` has
  authenticated a message).
- **Receiving**: look the cell up without changing anything; verify the MAC; on success, and
  only then, the cell is spent: marked, zeroed and written. A failed MAC changes nothing, so
  forged references cannot burn pad. A cell is spent on MAC success even if a later check fails.
- For link cells the receiver also keeps the highest `(block, cell)` it has accepted from the
  peer and refuses any link reference at or below it: an offer its sender abandoned stops being
  usable as soon as a later one is accepted.

### 6.3 Order of writes, and tidying at launch

On both sides of a pad-mixed exchange: the session is written durably first, then the pad file,
then anything is sent. (Safety never depends on the session file, only on the pad file; this
order is what leaves no crash point with a dead link.)

At launch, and after any change of session: a cell named by the session's stored accept is
marked spent if it is not; a reserved cell whose offer the session no longer holds is zeroed and
spent; a pending pad offer whose cell is not intact is dropped.

### 6.4 What leaves the phone

The pad never does: not block bytes, masks, keys, a phone's own contributions, or pool state.
None of them is ever written into session state, contact records, UI snapshots or logs; those
may hold only `pad_ref`, `pad_tag`, epochs and counts.

Session keys of every link, pad-seeded or not, are shared with the Apple Watch (through Apple's
phone-to-watch link) and with the notification extension, as in protocol 2, so that they can
open voice. For a pad-seeded link this is the one place its keys still depend on someone else's
key agreement; C3 holds for a phone used without the watch app, or with that sharing turned off.

Opened pad text is shown in the app only: never put in a notification, sent to the watch,
logged or written to disk.

### 6.5 Removing

Removing or blocking the contact, or "Remove one-time pad" (confirmed), deletes the pad file and
clears "has a pad" and "established" on this phone.

## 7. The pad in the link

### 7.1 Pad-mixed exchange

PQ_OFFER and PQ_ACCEPT gain two optional TLVs, always both or neither: `pad_ref` (0x58, 3
bytes) and `pad_tag` (0x59, 16 bytes). They are not part of the restart signature's input. An
exchange without them is exactly protocol 2.

**Initiator.** When it *creates* an offer it reserves a link cell
`mask ‖ offer_key ‖ accept_key` (§6.2) and adds `pad_ref` and

    pad_tag = Poly1305(offer_key, M_offer)
    M_offer = v2("pad-offer") ‖ channel_id ‖ initiator_id ‖ responder_id ‖ offer_id
              ‖ base_epoch (u16) ‖ kem_public_key (1568) ‖ dh_public_key (32) ‖ pad_ref

`initiator_id` and `responder_id` are 16-byte identity IDs; the cell is in the initiator's half.
A re-sent offer carries the same cell and tag (timestamps are outside the MAC input).

**Responder**, in this order:

1. If this offer ID is the one it last answered: re-send the stored accept (re-stamped, pad
   TLVs kept) and stop. No pad check, no counter.
2. If the offer has pad TLVs: look up the cell (§3, §6.2: a held link block, cell fresh and above
   the highest link cell accepted from this peer) and verify `pad_tag`. If anything fails,
   ignore the offer.
3. Apply the established rules (§7.3), then protocol 2's own checks (restart signature, timing).
   Only after all of these may an existing session be replaced for a restart.
4. Proceed as protocol 2 with

       transcript' = SHA-384(v2("pad-transcript") ‖ lo ‖ hi ‖ offer_id ‖ base_epoch (u16)
                             ‖ kem_public_key ‖ dh_public_key ‖ kem_ciphertext ‖ dh_public_key'
                             ‖ pad_ref)
       root'       = HKDF-SHA-384(ikm = kem_ss ‖ dh, salt = root, info = v2("ratchet") ‖ transcript')
                     XOR mask                                   (the root is 32 bytes)

   and an accept that carries the same `pad_ref` and

       pad_tag  = Poly1305(accept_key, M_accept)
       M_accept = v2("pad-accept") ‖ channel_id ‖ initiator_id ‖ responder_id ‖ offer_id
                  ‖ base_epoch (u16) ‖ kem_ciphertext (1568) ‖ dh_public_key' (32) ‖ pad_ref

5. Write the session, then spend the cell (§6.3), then send the accept.

**Initiator, on the accept.** It must carry the offer's `pad_ref` and a valid `pad_tag`, checked
*before* anything else touches the accept (in particular before ML-KEM decapsulation). Then it
derives `root'` the same way, writes the session, and zeroes the cell. An accept without pad
TLVs for an offer that had them is ignored, and the reverse.

The session records the epoch at which its chain was last pad-mixed (`padEpoch`). A session is
**pad-seeded** when it has one and its send epoch has reached it (so, for a responder, once the
initiator confirmed). It stays pad-seeded across ordinary rekeys: each new root is HKDF with the
previous root as salt. The responder's step-back (protocol 2: the initiator never saw our accept
and offers again from the same base) restores the previous `padEpoch` with the previous root;
the cell spent on the undone answer stays spent.

When two offers cross from the same base, the lower identity ID wins as in protocol 2. Padlink
does not change that rule.

### 7.2 When pad is mixed

- **First mix.** When a phone's pad is established (§7.3), it holds a fresh send-usable link
  cell, and its session is not pad-seeded. The low phone starts at once; the high phone starts
  only if the session is still not pad-seeded 60 seconds after it could have.
- **Restarts.** Every offer from base epoch 0 between phones with an established pad.
- Nothing else. All other rekeys are ordinary protocol-2 rekeys (daily, hybrid).

A pad offer from base epoch 0 does not expire: it is re-sent until it is answered, until we
answer the peer's offer, or until the user resets the link. A pad offer from a later base keeps
protocol 2's 24-hour life and is not made again by itself; the next pairing, or a valid pad tag
from the peer, lets it be tried again.

### 7.3 Established pad

A contact's pad becomes **established** on a phone when the phone holds at least four fresh
send-usable link cells for it (two link blocks: the three heavy ticks of §5.4 come no earlier),
or when it verifies a `pad_tag` from it. The flag is kept with the contact until the pad is
removed. From then on, for that contact:

1. The phone answers, and sends, a pad-less offer only from a base epoch at which its session is
   pad-seeded. From any other base, 0 included, it handles only pad-mixed offers, and a
   step-back never replaces a pad-mixed epoch with a pad-less one. (After establishment every
   epoch change is either pad-mixed or starts from a pad-seeded epoch.) A refused pad-less
   restart is counted, with its date, for the contact page.
2. Until the session is pad-seeded, the contact is treated as protocol 2 treats epoch 0: no
   voice, call alert, one-time keys or group key go to it. The app says the link is being
   secured with the pad.
3. On becoming established, a pending pad-less offer from base epoch 0 is discarded.
4. The phone does not start over while it holds an unconfirmed answer to a pad offer; a reset
   then re-sends the accept. A reset that would only replace a pending base-0 pad offer keeps
   that offer. A phone that may not send a restart (no fresh link cell) keeps its session.
5. A user reset costs one link cell: the app shows how many restarts are left and asks first.
   Automatic restarts on an established contact happen at most once in 24 hours and never take
   the last link cell.
6. With no fresh link cell left the phone cannot restart the link; the contact page says so and
   that pairing again in person refills it.

A phone that holds blocks but is not established treats the link exactly as protocol 2 does; it
becomes established when the other phone's pad offer verifies.

## 8. Pad-sealed text

Only on a direct (two-person) channel, only as the text of a CALL_ALERT, at most 63 bytes of
UTF-8 (enforced while typing; never truncated). A text is pad-sealed only when the sender chose
it for that message. If it cannot be pad-sealed (no fresh text cell, link not ready) it is **not
sent**: there is no fallback to another kind of text. A call alert with no text is a bare
protocol-2 page and uses no pad.

    cell      = mac_key (32) ‖ stream (64)                a fresh text cell of the sender's half
    plain     = len (u8, 1…63) ‖ text ‖ zeros to 64 bytes
    ct        = plain XOR stream
    tag       = Poly1305(mac_key, v2("pad-text") ‖ channel_id ‖ sender_id ‖ message_id
                                  ‖ pad_ref ‖ timestamp (u64, ms) ‖ ct)
    pad_text  = pad_ref (3) ‖ ct (64) ‖ tag (16)          83 bytes

`sender_id` is the sender's 16-byte identity ID; `message_id` the packet's; `timestamp` the
CALL_ALERT's own timestamp field, fixed when the text is sealed.

**Inside protocol 2, not instead of it.** The CALL_ALERT carries `ephemeral_key` and `envelope`
exactly as for a protocol-2 text (the text key wrapped to a one-time prekey), and, in place of
`sealed_text`, `pad_sealed` (0x5A): AES-256-GCM of the 83-byte `pad_text` under
`HKDF(text_key, info = v2("alert-pad"))`, zero nonce, the message ID as associated data. So a
pad text keeps protocol 2's per-message forward secrecy outside the pad. A CALL_ALERT never
carries both `sealed_text` and `pad_sealed`. Pad TLVs on a group channel are rejected.

**Receiver.** Remove the protocol-2 layers; look the cell up (a held text block, cell 0 or 1,
fresh); verify the tag; the cell is now spent (§6.2); XOR; check `1 ≤ len ≤ 63`, that the rest is
zero and that the text is valid UTF-8; apply the call alert's age limit to the authenticated
timestamp. A text is labelled "one-time pad" only because its tag verified, never because of a
flag in the packet. A second copy of the same message (cell already spent) is dropped silently;
any other failure shows the call alert with "a one-time-pad message could not be opened".

**Delivery.** Pad texts are opened only by the app while it is on screen. Everything else (the
notification extension, the app in the background, Do Not Disturb, the phone while the Apple
Watch is in charge) removes the protocol-2 layers, keeps the inner envelope
`channel_id ‖ sender_id ‖ message_id ‖ timestamp ‖ pad_text` in a file the app reads when it
comes to the screen, and announces "One-time-pad message from …. Open NXTPTT to read it." The
envelope is sealed bytes and safe to keep; the pad MAC covers everything in it. The watch does
nothing with pad texts. An opened text stays on screen, in memory only, until dismissed.

## 9. What it costs, and what can go wrong for honest users

Told to both people before they turn it on: short messages that need the pad to read; voice
keys that no longer rest on public-key maths; and **if either phone loses its pad, this link
stops until you pair again in person or remove the pad.**

| Situation | What the phones say | Way out |
|---|---|---|
| The other phone lost its pad (reinstall, restore, removed it) | Ours: pad-less restarts refused, offers unanswered. Theirs, on receiving pad fields it cannot use: "their phone still holds a one-time pad for this link". | Pair again, or remove the pad on the phone that still has it. |
| This phone's pad is gone but the contact is flagged | "The one-time pad for this link is no longer on this phone." | Pair again, or remove the pad. |
| Out of link cells and the link needs a restart | "Pad used up." | The other person resets (if they have a cell), or pair again. |
| Established on one phone only (the phones parted a frame early) | The other phone never gave its three ticks. | The established phone's pad offer establishes the other; if the link is stuck, the established phone resets it. |
| A pad offer is being withheld | "Securing the link with the one-time pad…" | Nothing goes out meanwhile, by design (§7.3 rule 2). |

Words: the app says "one-time pad" only on pad-sealed texts and in the pad section of the
contact page; never on or beside the talk control, the lock indicator or a voice message. A
link is "pad-seeded", never "one-time-pad encrypted".

## 10. Wire registry

| Tag | Name | Where |
|---|---|---|
| 0x58 | pad_ref (3 bytes) | PQ_OFFER, PQ_ACCEPT |
| 0x59 | pad_tag (16 bytes) | PQ_OFFER, PQ_ACCEPT |
| 0x5A | pad_sealed (83 + 16 bytes) | CALL_ALERT |

Labels under `v2(...)`: `pad-offer`, `pad-accept`, `pad-transcript`, `pad-text`, `alert-pad`.
Other labels: `"NXTPTT pad block"`, `"NXTPTT pad mix"`, `"NXTPTT pad out"`.
Orbit: pad frames are `kind 0, total 200`, session byte `0x4C` (low phone) or `0x48` (high
phone); DATA `index 0…15`, STATUS `index 16`.

## 11. Open before this may be called more than an estimate

- A1 measured: raw sensor data from each supported phone through SP 800-90B.
- The optical pad phase timed on two real phones (rate, memory, whether the pool ever stalls).
- One erase-and-restore on a phone, to confirm the pad is gone afterwards.
- Independent review.

## 12. Reserved for Padlink 2

- Pad-sealed voice: needs an in-person pad channel over a hundred times faster, and a low-rate
  codec mode.
- Privacy amplification over the optical exchange.
- Pad for groups.
