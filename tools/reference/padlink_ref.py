#!/usr/bin/env python3
"""Executable reference for Padlink 1, the one-time-pad layer of NXTPTT (docs/PADLINK.md).

It implements, independently of the Swift package: Poly1305 one-time tags, pad references, block
kinds and cell offsets, the three MAC inputs, sealing and opening a pad text, the block digest of
the optical exchange, and the transcript and root of a pad-mixed key exchange.

Run it directly to regenerate the shared test vectors:

    python3 tools/reference/padlink_ref.py > Packages/EPTTCore/Tests/EPTTCoreTests/Fixtures/padlink_vectors.json

Or check that the committed vectors are still current:

    python3 tools/reference/padlink_ref.py --check Packages/EPTTCore/Tests/EPTTCoreTests/Fixtures/padlink_vectors.json

Every "random" input is derived from SHA-256 of a label, so the file is reproducible. None of it
is real pad: these are test vectors only.

Requires the `cryptography` package.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import struct
import sys

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.poly1305 import Poly1305

VERSION = 1

# Geometry (§3)
BLOCK_LEN, HALF_LEN, CELL_LEN, KEY_LEN, STREAM_LEN = 384, 192, 96, 32, 64
MAX_TEXT, PAD_TEXT_LEN, TAG_LEN = 63, 83, 16
CHUNK_LEN, CHUNKS = 24, 16

# TLV tags (§10)
T_PAD_REF, T_PAD_TAG, T_PAD_SEALED = 0x58, 0x59, 0x5A

KEM_LEN = 1568


# ---------------------------------------------------------------- primitives

def sha256(*parts: bytes) -> bytes:
    h = hashlib.sha256()
    for p in parts:
        h.update(p)
    return h.digest()


def sha384(*parts: bytes) -> bytes:
    h = hashlib.sha384()
    for p in parts:
        h.update(p)
    return h.digest()


def hkdf(ikm: bytes, salt: bytes, info: bytes, length: int = 32) -> bytes:
    """HKDF-SHA-384 (protocol 2)."""
    return HKDF(algorithm=hashes.SHA384(), length=length, salt=salt or None, info=info).derive(ikm)


def v2(label: str) -> bytes:
    return b"NXTPTT/2 " + label.encode()


def u16(v: int) -> bytes: return struct.pack(">H", v)
def u64(v: int) -> bytes: return struct.pack(">Q", v)


def xor(a: bytes, b: bytes) -> bytes:
    assert len(a) == len(b)
    return bytes(x ^ y for x, y in zip(a, b))


def poly1305(key: bytes, message: bytes) -> bytes:
    """Poly1305 (RFC 8439 §2.5) as a one-time authenticator: one key, one message."""
    assert len(key) == KEY_LEN
    p = Poly1305(key)
    p.update(message)
    return p.finalize()


def poly1305_verify(tag: bytes, key: bytes, message: bytes) -> bool:
    """§2: wrong lengths are refused before computing; an all-zero key never verifies."""
    if len(key) != KEY_LEN or len(tag) != TAG_LEN or key == bytes(KEY_LEN):
        return False
    return hmac.compare_digest(poly1305(key, message), tag)


# ---------------------------------------------------------------- blocks and cells (§3)

def pad_ref(block: int, cell: int) -> bytes:
    assert 0 <= block <= 0xFFFF and cell in (0, 1)
    return u16(block) + bytes([cell])


def parse_pad_ref(data: bytes) -> tuple[int, int] | None:
    if len(data) != 3 or data[2] > 1:
        return None
    return struct.unpack(">H", data[:2])[0], data[2]


def block_kind(block: int) -> str:
    """Even blocks key link restarts, odd blocks key texts."""
    return "link" if block % 2 == 0 else "text"


def cell_offset(owner_is_low: bool, cell: int) -> int:
    """Where cell `cell` of the low or the high phone's half starts in a block."""
    return (0 if owner_is_low else HALF_LEN) + CELL_LEN * cell


def cell_bytes(block_bytes: bytes, owner_is_low: bool, cell: int) -> bytes:
    assert len(block_bytes) == BLOCK_LEN
    o = cell_offset(owner_is_low, cell)
    return block_bytes[o:o + CELL_LEN]


def link_cell(block_bytes: bytes, owner_is_low: bool, cell: int) -> tuple[bytes, bytes, bytes]:
    """(mask, offer_key, accept_key)."""
    c = cell_bytes(block_bytes, owner_is_low, cell)
    return c[:32], c[32:64], c[64:]


def text_cell(block_bytes: bytes, owner_is_low: bool, cell: int) -> tuple[bytes, bytes]:
    """(mac_key, stream)."""
    c = cell_bytes(block_bytes, owner_is_low, cell)
    return c[:32], c[32:]


def block_digest(card_low: bytes, card_high: bytes, r: int, block_bytes: bytes) -> bytes:
    """D(r) of §5.1. Zero means "no digest" on the wire, so a zero result becomes 00…01."""
    assert len(block_bytes) == BLOCK_LEN
    d = sha256(b"NXTPTT pad block", card_low, card_high, u16(r), block_bytes)[:8]
    return bytes(7) + b"\x01" if d == bytes(8) else d


# ---------------------------------------------------------------- MAC inputs (§7.1, §8)

def m_offer(channel_id: bytes, initiator_id: bytes, responder_id: bytes, offer_id: bytes, base_epoch: int,
            kem_public_key: bytes, dh_public_key: bytes, ref: bytes) -> bytes:
    assert (len(channel_id), len(initiator_id), len(responder_id), len(offer_id)) == (16, 16, 16, 8)
    assert (len(kem_public_key), len(dh_public_key), len(ref)) == (KEM_LEN, 32, 3)
    return (v2("pad-offer") + channel_id + initiator_id + responder_id + offer_id + u16(base_epoch)
            + kem_public_key + dh_public_key + ref)


def m_accept(channel_id: bytes, initiator_id: bytes, responder_id: bytes, offer_id: bytes, base_epoch: int,
             kem_ciphertext: bytes, dh_public_key_responder: bytes, ref: bytes) -> bytes:
    assert (len(channel_id), len(initiator_id), len(responder_id), len(offer_id)) == (16, 16, 16, 8)
    assert (len(kem_ciphertext), len(dh_public_key_responder), len(ref)) == (KEM_LEN, 32, 3)
    return (v2("pad-accept") + channel_id + initiator_id + responder_id + offer_id + u16(base_epoch)
            + kem_ciphertext + dh_public_key_responder + ref)


def text_mac_input(channel_id: bytes, sender_id: bytes, message_id: bytes, ref: bytes, timestamp: int,
                   ct: bytes) -> bytes:
    assert (len(channel_id), len(sender_id), len(message_id), len(ref), len(ct)) == (16, 16, 8, 3, STREAM_LEN)
    return v2("pad-text") + channel_id + sender_id + message_id + ref + u64(timestamp) + ct


# ---------------------------------------------------------------- pad-sealed text (§8)

def seal_text(block_bytes: bytes, block: int, sender_is_low: bool, cell: int, channel_id: bytes,
              sender_id: bytes, message_id: bytes, timestamp: int, text: str) -> dict:
    """Seals `text` with one text cell of the sender's half. Returns every intermediate value."""
    raw = text.encode()
    assert block_kind(block) == "text" and 1 <= len(raw) <= MAX_TEXT
    mac_key, stream = text_cell(block_bytes, sender_is_low, cell)
    plain = bytes([len(raw)]) + raw + bytes(STREAM_LEN - 1 - len(raw))
    ct = xor(plain, stream)
    ref = pad_ref(block, cell)
    mac_input = text_mac_input(channel_id, sender_id, message_id, ref, timestamp, ct)
    tag = poly1305(mac_key, mac_input)
    return {"plain": plain, "ct": ct, "mac_input": mac_input, "tag": tag, "pad_text": ref + ct + tag}


class Pad:
    """The receiving side of a pad, just enough to follow §8 "Receiver": the blocks held and which
    cells of the peer's half are spent."""

    def __init__(self, local_is_low: bool, blocks: dict[int, bytes]):
        self.local_is_low = local_is_low
        self.blocks = {i: bytearray(b) for i, b in blocks.items()}
        self.spent: set[tuple[int, int]] = set()

    def open_text(self, pad_text: bytes, channel_id: bytes, sender_id: bytes, message_id: bytes,
                  timestamp: int) -> tuple[str, str | None]:
        """("opened", text), ("duplicate", None) or ("failed", None)."""
        if len(pad_text) != PAD_TEXT_LEN:
            return "failed", None
        parsed = parse_pad_ref(pad_text[:3])
        if parsed is None:
            return "failed", None
        block, cell = parsed
        if block_kind(block) != "text" or block not in self.blocks:
            return "failed", None
        if (block, cell) in self.spent:
            return "duplicate", None
        mac_key, stream = text_cell(bytes(self.blocks[block]), not self.local_is_low, cell)
        ct, tag = pad_text[3:67], pad_text[67:]
        if not poly1305_verify(tag, mac_key, text_mac_input(channel_id, sender_id, message_id, pad_text[:3],
                                                            timestamp, ct)):
            return "failed", None
        # Authentic: the cell is spent (marked and zeroed) whatever the checks below find.
        self.spent.add((block, cell))
        o = cell_offset(not self.local_is_low, cell)
        self.blocks[block][o:o + CELL_LEN] = bytes(CELL_LEN)
        plain = xor(ct, stream)
        n = plain[0]
        if not 1 <= n <= MAX_TEXT or any(plain[1 + n:]):
            return "failed", None
        try:
            return "opened", plain[1:1 + n].decode("utf-8")
        except UnicodeDecodeError:
            return "failed", None


def alert_pad_key(text_key: bytes) -> bytes:
    """The key of `pad_sealed`, from the text key the CALL_ALERT's envelope wraps."""
    return hkdf(text_key, b"", v2("alert-pad"))


def pad_sealed(text_key: bytes, message_id: bytes, pad_text: bytes) -> bytes:
    """AES-256-GCM of the 83-byte pad_text: zero nonce, the message ID as associated data."""
    assert len(pad_text) == PAD_TEXT_LEN
    return AESGCM(alert_pad_key(text_key)).encrypt(bytes(12), pad_text, message_id)


# ---------------------------------------------------------------- pad-mixed exchange (§7.1)

def pad_transcript(id_a: bytes, id_b: bytes, offer_id: bytes, base_epoch: int, kem_public_key: bytes,
                   dh_public_key: bytes, kem_ciphertext: bytes, dh_public_key_responder: bytes, ref: bytes) -> bytes:
    lo, hi = sorted([id_a, id_b])
    return sha384(v2("pad-transcript"), lo, hi, offer_id, u16(base_epoch), kem_public_key, dh_public_key,
                  kem_ciphertext, dh_public_key_responder, ref)


def pad_root(root: bytes, kem_ss: bytes, dh: bytes, transcript: bytes, mask: bytes) -> tuple[bytes, bytes]:
    """(HKDF output before the mask, root'). root' = HKDF(kem_ss ‖ dh, salt = root, v2("ratchet") ‖ transcript') XOR mask."""
    unmasked = hkdf(kem_ss + dh, root, v2("ratchet") + transcript)
    return unmasked, xor(unmasked, mask)


# ---------------------------------------------------------------- vectors

def h(b: bytes) -> str:
    return b.hex()


def det(label: str, n: int) -> bytes:
    """Deterministic bytes: SHA-256(label ‖ counter), concatenated."""
    out, i = b"", 0
    while len(out) < n:
        out += hashlib.sha256(label.encode() + i.to_bytes(4, "big")).digest()
        i += 1
    return out[:n]


def kem_shaped(label: str) -> bytes:
    """1568 bytes with the shape of an ML-KEM-1024 public key (1024 twelve-bit numbers below
    q = 3329, then 32 bytes), so that a decoder's range check lets it through. Not a real key."""
    raw = det(label, 2048 + 32)
    out = bytearray()
    for i in range(0, 2048, 4):
        a = int.from_bytes(raw[i:i + 2], "big") % 3329
        b = int.from_bytes(raw[i + 2:i + 4], "big") % 3329
        out += bytes([a & 0xFF, (a >> 8) | ((b & 0x0F) << 4), b >> 4])
    return bytes(out) + raw[2048:]


def build_vectors() -> dict:
    # RFC 8439 §2.5.2, so a broken Poly1305 binding cannot produce a consistent file.
    assert poly1305(bytes.fromhex("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b"),
                    b"Cryptographic Forum Research Group").hex() == "a8061dc1305136c6c22b8baf0c0127a9"
    assert not poly1305_verify(bytes(16), bytes(32), b"anything")

    low_id, high_id = sorted([det("identity one", 16), det("identity two", 16)])
    channel_id = sha256(b"ePTT/1 direct-id", low_id, high_id)[:16]
    blocks = {i: det(f"pad block {i}", BLOCK_LEN) for i in range(4)}

    v: dict = {
        "version": VERSION,
        "geometry": {"block": BLOCK_LEN, "half": HALF_LEN, "cell": CELL_LEN, "key": KEY_LEN, "stream": STREAM_LEN,
                     "max_text": MAX_TEXT, "pad_text": PAD_TEXT_LEN, "chunk": CHUNK_LEN, "chunks": CHUNKS},
        "tags": {"pad_ref": T_PAD_REF, "pad_tag": T_PAD_TAG, "pad_sealed": T_PAD_SEALED},
        "low_id": h(low_id), "high_id": h(high_id), "channel_id": h(channel_id),
    }

    v["pad_refs"] = {
        "valid": [{"block": b, "cell": c, "encoded": h(pad_ref(b, c)), "kind": block_kind(b)}
                  for b, c in [(0, 0), (0, 1), (1, 0), (1, 1), (2, 0), (255, 1), (256, 0), (0x1234, 1),
                               (0xFFFE, 0), (0xFFFF, 1)]],
        # Wrong length, or a cell that does not exist.
        "invalid": ["", "00", "0000", "00000000", "000002", "0001ff", "ffff80"],
    }
    for bad in v["pad_refs"]["invalid"]:
        assert parse_pad_ref(bytes.fromhex(bad)) is None
    for good in v["pad_refs"]["valid"]:
        assert parse_pad_ref(bytes.fromhex(good["encoded"])) == (good["block"], good["cell"])

    v["blocks"] = []
    for i, bytes_ in blocks.items():
        entry: dict = {"index": i, "kind": block_kind(i), "bytes": h(bytes_), "cells": []}
        for owner_is_low in (True, False):
            for cell in (0, 1):
                c: dict = {"owner": "low" if owner_is_low else "high", "cell": cell,
                           "offset": cell_offset(owner_is_low, cell), "ref": h(pad_ref(i, cell))}
                if block_kind(i) == "link":
                    c["mask"], c["offer_key"], c["accept_key"] = map(h, link_cell(bytes_, owner_is_low, cell))
                else:
                    c["mac_key"], c["stream"] = map(h, text_cell(bytes_, owner_is_low, cell))
                entry["cells"].append(c)
        v["blocks"].append(entry)

    card_low, card_high = det("contact card low", 187), det("contact card high", 203)
    v["block_digest"] = {
        "card_low": h(card_low), "card_high": h(card_high),
        "digests": [{"index": i, "digest": h(block_digest(card_low, card_high, i, b))} for i, b in blocks.items()],
        # The same bytes under another index, and with the cards swapped, give other digests.
        "block_0_as_index_2": h(block_digest(card_low, card_high, 2, blocks[0])),
        "block_0_cards_swapped": h(block_digest(card_high, card_low, 0, blocks[0])),
    }

    texts = [
        ("low", 1, 0, "On my way."),
        ("low", 1, 1, "k"),
        ("high", 1, 0, "x" * 63),
        ("high", 3, 1, "Gate 4 — 23:00 ✓ déjà vu \U0001F512"),
    ]
    v["texts"] = []
    for n, (sender, block, cell, text) in enumerate(texts):
        sender_is_low = sender == "low"
        sender_id = low_id if sender_is_low else high_id
        message_id = det(f"text message id {n}", 8)
        timestamp = 1_800_000_000_000 + 1000 * n
        s = seal_text(blocks[block], block, sender_is_low, cell, channel_id, sender_id, message_id, timestamp, text)
        assert len(s["pad_text"]) == PAD_TEXT_LEN and len(s["mac_input"]) == 132

        # The peer opens it once; a second copy is a duplicate; nothing else opens it.
        peer = Pad(not sender_is_low, blocks)
        args = (channel_id, sender_id, message_id, timestamp)
        wrong = bytearray(s["pad_text"]); wrong[40] ^= 0x01
        assert peer.open_text(bytes(wrong), *args) == ("failed", None)
        assert peer.open_text(s["pad_text"], channel_id, sender_id, message_id, timestamp + 1) == ("failed", None)
        assert Pad(sender_is_low, blocks).open_text(s["pad_text"], *args) == ("failed", None)
        assert peer.open_text(s["pad_text"], *args) == ("opened", text)
        assert peer.open_text(s["pad_text"], *args) == ("duplicate", None)

        v["texts"].append({
            "sender": sender, "sender_id": h(sender_id), "block": block, "cell": cell, "text": text,
            "text_utf8": h(text.encode()), "message_id": h(message_id), "timestamp": timestamp,
            "plain": h(s["plain"]), "ct": h(s["ct"]), "mac_input": h(s["mac_input"]), "tag": h(s["tag"]),
            "pad_text": h(s["pad_text"]),
        })

    text_key = det("alert text key", 32)
    first = v["texts"][0]
    v["alert_pad"] = {
        "text_key": h(text_key), "key": h(alert_pad_key(text_key)), "message_id": first["message_id"],
        "pad_text": first["pad_text"],
        "pad_sealed": h(pad_sealed(text_key, bytes.fromhex(first["message_id"]), bytes.fromhex(first["pad_text"]))),
    }
    assert len(bytes.fromhex(v["alert_pad"]["pad_sealed"])) == PAD_TEXT_LEN + 16

    # Two pad-mixed exchanges: a restart from epoch 0 started by the low phone, and a first mix
    # from a later epoch started by the high phone. The link cell is in the initiator's half.
    v["exchanges"] = []
    for n, (initiator, block, cell, base_epoch) in enumerate([("low", 0, 1, 0), ("high", 2, 0, 7)]):
        initiator_is_low = initiator == "low"
        initiator_id, responder_id = (low_id, high_id) if initiator_is_low else (high_id, low_id)
        offer_id = det(f"offer id {n}", 8)
        kem_public_key = kem_shaped(f"kem public key {n}")
        kem_ciphertext = det(f"kem ciphertext {n}", KEM_LEN)
        dh_public_key = det(f"dh public key {n}", 32)
        dh_public_key_responder = det(f"dh public key responder {n}", 32)
        kem_ss, dh, root = det(f"kem shared secret {n}", 32), det(f"dh shared secret {n}", 32), det(f"root {n}", 32)
        ref = pad_ref(block, cell)
        mask, offer_key, accept_key = link_cell(blocks[block], initiator_is_low, cell)

        offer_input = m_offer(channel_id, initiator_id, responder_id, offer_id, base_epoch, kem_public_key,
                              dh_public_key, ref)
        accept_input = m_accept(channel_id, initiator_id, responder_id, offer_id, base_epoch, kem_ciphertext,
                                dh_public_key_responder, ref)
        assert (len(offer_input), len(accept_input)) == (1679, 1680)
        transcript = pad_transcript(initiator_id, responder_id, offer_id, base_epoch, kem_public_key, dh_public_key,
                                    kem_ciphertext, dh_public_key_responder, ref)
        assert transcript == pad_transcript(responder_id, initiator_id, offer_id, base_epoch, kem_public_key,
                                            dh_public_key, kem_ciphertext, dh_public_key_responder, ref)
        unmasked, root_next = pad_root(root, kem_ss, dh, transcript, mask)
        v["exchanges"].append({
            "initiator": initiator, "initiator_id": h(initiator_id), "responder_id": h(responder_id),
            "block": block, "cell": cell, "pad_ref": h(ref),
            "mask": h(mask), "offer_key": h(offer_key), "accept_key": h(accept_key),
            "offer_id": h(offer_id), "base_epoch": base_epoch,
            "kem_public_key": h(kem_public_key), "dh_public_key": h(dh_public_key),
            "kem_ciphertext": h(kem_ciphertext), "dh_public_key_responder": h(dh_public_key_responder),
            # The MAC inputs are 1679 and 1680 bytes; their SHA-256 stands in for them here.
            "m_offer_length": len(offer_input), "m_offer_sha256": h(sha256(offer_input)),
            "offer_tag": h(poly1305(offer_key, offer_input)),
            "m_accept_length": len(accept_input), "m_accept_sha256": h(sha256(accept_input)),
            "accept_tag": h(poly1305(accept_key, accept_input)),
            "kem_ss": h(kem_ss), "dh": h(dh), "root": h(root),
            "transcript": h(transcript), "root_unmasked": h(unmasked), "root_next": h(root_next),
        })
    return v


def main() -> int:
    vectors = json.dumps(build_vectors(), indent=2, sort_keys=True) + "\n"
    if len(sys.argv) == 3 and sys.argv[1] == "--check":
        with open(sys.argv[2]) as f:
            if f.read() != vectors:
                print(f"{sys.argv[2]} is stale; regenerate it with this script", file=sys.stderr)
                return 1
        print("vectors up to date")
        return 0
    sys.stdout.write(vectors)
    return 0


if __name__ == "__main__":
    sys.exit(main())
