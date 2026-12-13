# BLE-SPEC v1 — LinkUp wire contract

Status: **v1.3.1** (v1.3 SPEC_CHANGE for LOW-1 `1956db39` + LOW-2 `5ddf4461`, plus v1.3.1 `LOC` flags for RADAR-3 `932ebc1a`, see §12; backward-compatible with v1.2) · Owner: BLE/crypto contract architect
Reviewers required before implementation starts: Team lead (`alex-claude`), QA/interop owner, Android owner, iOS owner (`ACK` on the task thread).
After approval, any change to this file is a `SPEC_CHANGE` to `@all`. Protocol freeze after hour 14.

This document is the single source of truth for every byte that crosses the air between Android and iOS.
If code and this file disagree, this file wins and the code is the bug.

**v1 scope cuts (binding):** no general mesh routing (max 2 relays), no on-device ML, no end-to-end
encryption of user chat messages (`MSG`). Organizer broadcasts (`BCAST`) and mutual friend requests
(`FRIEND_REQ`, v1.3) are Ed25519-signed; opt-in direct friend location frames (`LOC`, v1.3) are
pairwise AEAD-encrypted (`X25519 + HKDF-SHA256 + AES-256-GCM`).

---

## 1. Conventions

- **Byte order: big-endian (network order) for every multi-byte integer.** No exceptions.
- Strings are UTF-8, never NUL-terminated, always length-prefixed or length-implied.
- `u8`, `u16`, `u32` are unsigned. `bytes[n]` is a fixed-size raw byte array.
- Offsets are zero-based from the first byte of the structure named.
- "MUST / SHOULD / MAY" as in RFC 2119.
- Hex in this file is lowercase; examples in §9 are produced by `docs/spec_examples.py` and checked by it.

## 2. Identities

| Name | Type | Definition |
|---|---|---|
| `user_id` | `bytes[8]` | 8 random bytes from a CSPRNG, generated once at first launch, stored on device. Never all `0x00`, never all `0xff`. |
| `BROADCAST_ID` | `bytes[8]` | `ff ff ff ff ff ff ff ff`. Only valid as `dst_id` of a `BCAST` frame. |
| `org_src_id` | `bytes[8]` | First 8 bytes of `SHA-256(organizer_public_key)`. Used as `src_id` of a `BCAST`. |
| `msg_id` | `bytes[8]` | 8 random bytes from a CSPRNG, chosen by the originator. **The dedup key.** Never changed by relays. |

A user's display name is 1–32 bytes of UTF-8 (truncate at a code-point boundary, not mid-character).

## 3. GATT layout

Every phone runs **both roles at once**: GATT peripheral (advertises, hosts the service) and GATT central
(scans, connects, writes). The **sender is always the central**: to deliver a frame to a peer, connect to
the peer's peripheral and write to its `INBOX`. There is no notify/indicate path in v1.

| Item | UUID | Properties | Value |
|---|---|---|---|
| Service `LINKUP` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00` | primary | — |
| Characteristic `IDENTITY` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a01` | read | §3.2 |
| Characteristic `INBOX` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a02` | write (with response) | one chunk, §4 |

### 3.1 Advertising

- The advertisement MUST contain the complete 128-bit service UUID `LINKUP` (flags 3 B + UUID 18 B = 21 B,
  fits the legacy 31-byte advertisement on both platforms).
- Nothing else is required. Android MAY add a local name; iOS cannot add manufacturer/service data, so
  **no field may depend on advertisement payload**. Identity is read over GATT.
- **v1 discovery is foreground-only.** An iOS app in background moves its service UUID to Apple's
  proprietary overflow area, which Android cannot match. v1 does not support it: the demo runs with every
  app in foreground. Android scanners filter on the `LINKUP` service UUID.
- Android MUST NOT call `setIncludeDeviceName(true)` on the primary advertisement (flags + 128-bit UUID
  leave no room; a long adapter name fails with `ADVERTISE_FAILED_DATA_TOO_LARGE`). It MAY put the name in
  the scan response; nothing may depend on it.

### 3.2 `IDENTITY` value

| Offset | Size | Type | Field |
|---|---|---|---|
| 0 | 8 | `bytes[8]` | `user_id` |
| 8 | 1 | `u8` | `name_len`, 1..32 |
| 9 | `name_len` | UTF-8 | display name |

Total 10..41 bytes. The value can exceed one ATT packet at MTU 23, so the peripheral MUST honour the read
`offset` (Android `onCharacteristicReadRequest(..., offset, ...)`: return `value[offset:]`; iOS does this for
a static value). A central reads it once per newly seen peripheral and caches
`(platform peripheral handle) → user_id`. Android peers rotate their address (RPA) about every 15 min: a new
handle means a new `IDENTITY` read, after which radar state is keyed by `user_id`, not by handle. RSSI for the friend radar comes from scan results
(or `readRSSI` while connected) keyed by that handle; the signal module (`core/signal/`) owns filtering.

### 3.3 Connection and MTU

- Central requests ATT MTU **185** after connecting (Android `connectGatt(..., TRANSPORT_LE)`, then
  `requestMtu(185)`, then **`W = min(mtu − 3, 512)`** from `onMtuChanged`: Android 14+ (API 34+) may
  negotiate 517 regardless of the request, and 514 would exceed the 512-byte attribute maximum). iOS negotiates automatically: **`W = min(512, peripheral.maximumWriteValueLength(for:
  .withoutResponse))`**. Do NOT use `.withResponse` for sizing: it returns 512 (the long-write limit) and
  would trigger prepared writes, which §4 does not use.
- `W` is the usable write size, `negotiated_MTU − 3`. Implementations MUST work at the minimum MTU 23
  (`W = 20`). No prepared/long writes: every chunk fits in one ATT Write Request.
- One write = one chunk (§4). Writes are **with response**, sequential; the next chunk is written only
  after the previous write's response.
- A central MUST disconnect once no frame is eligible for that peer (§6.2 `sent_to`), MUST NOT reconnect to
  the same peer for 10 s unless a new frame becomes eligible for it, and MUST NOT hold more than 4
  simultaneous outbound connections.

## 4. Chunk (link layer, one GATT write)

Frames up to 512 bytes are split into chunks so they fit any MTU.

| Offset | Size | Type | Field |
|---|---|---|---|
| 0 | 2 | `u16` | `frame_seq` — per (central → peripheral) link counter, wraps at 65535 |
| 2 | 1 | `u8` | `chunk_idx`, 0-based |
| 3 | 1 | `u8` | `chunk_count`, 1..255 |
| 4 | `W − 4` max | bytes | slice of the frame |

Rules:

- Chunk payload size is `W − 4` for every chunk except possibly the last.
- The receiver reassembles per `(connection, frame_seq)` by concatenating chunks in `chunk_idx` order.
- A chunk with `chunk_idx >= chunk_count`, or a mismatch in `chunk_count` within one `frame_seq`, discards
  that `frame_seq`. Incomplete reassemblies are discarded after 10 s or on disconnect.
- A reassembled frame larger than 512 bytes is discarded. A chunk shorter than 5 bytes is discarded.

## 5. Frame (network layer)

### 5.1 Header — fixed 38 bytes

| Offset | Size | Type | Field | Notes |
|---|---|---|---|---|
| 0 | 1 | `u8` | `version` | `0x01`. Unknown version → drop. |
| 1 | 1 | `u8` | `type` | `0x01` MSG, `0x02` RECEIPT, `0x03` BCAST, `0x04` LOC (v1.3), `0x05` FRIEND_REQ (v1.3), `0x06` FRIEND_ACK (v1.3), `0x07` FRIEND_CONFIRM (v1.3). Other → drop. |
| 2 | 1 | `u8` | `flags` | bit 0 `NEEDS_RECEIPT` (MSG only; MUST be 0 for all other types). Bits 1–7 MUST be 0 on send, ignored on receive. |
| 3 | 1 | `u8` | `hop_count` | Relays already traversed. `0` at origin. **Mutable** (incremented by each relay). MUST be `0` for `LOC`, `FRIEND_REQ`, `FRIEND_ACK`, and `FRIEND_CONFIRM`. |
| 4 | 1 | `u8` | `max_hops` | Max relays allowed. MUST be 0..2 (`0` only for `LOC`, `FRIEND_REQ`, `FRIEND_ACK`, `FRIEND_CONFIRM`). Over limit → drop. Default `2` (`0` for `LOC`/pairing frames). |
| 5 | 1 | `u8` | `reserved` | `0x00` on send, ignored on receive. |
| 6 | 8 | `bytes[8]` | `msg_id` | Dedup key, §6.1. |
| 14 | 4 | `u32` | `created_at` | Unix seconds at origin. |
| 18 | 2 | `u16` | `ttl_sec` | Expiry = `created_at + ttl_sec`. MUST be 1..21600 (6 h). |
| 20 | 8 | `bytes[8]` | `src_id` | Originator `user_id` (or `org_src_id` for BCAST). All-`00` or all-`ff` → drop. |
| 28 | 8 | `bytes[8]` | `dst_id` | Recipient `user_id`. MUST be `BROADCAST_ID` if and only if `type` is BCAST, else drop. All-`00` → drop. |
| 36 | 2 | `u16` | `payload_len` | Length of payload in bytes. |

### 5.2 Body

| Offset | Size | Field |
|---|---|---|
| 38 | `8 × hop_count` | **Hop Trace**: `user_id` of each relay, in traversal order (first relay first). |
| 38 + 8·`hop_count` | `payload_len` | Payload, §5.3. |
| after payload | 64 | Ed25519 signature — **`BCAST`, `FRIEND_REQ`, `FRIEND_ACK`, and `FRIEND_CONFIRM` only**, §7. Not counted in `payload_len`. |

Total frame length MUST equal `38 + 8·hop_count + payload_len (+ 64 if BCAST, FRIEND_REQ, FRIEND_ACK, or FRIEND_CONFIRM)`; any other length → drop.
`hop_count > max_hops` → drop. Max frame 512 bytes.

### 5.3 Payloads

**MSG (`0x01`)** — UTF-8 text, `payload_len` 1..280. `dst_id` is a paired friend's `user_id`.

**RECEIPT (`0x02`)** — `payload_len` exactly 8: the `msg_id` of the MSG being acknowledged. Sent by the final
recipient to the MSG's `src_id` as a new frame (new random `msg_id`, `hop_count 0`, `max_hops 2`,
`ttl_sec` 3600, `flags 0`). Lets the sender show "delivered" plus the trace it came back on.

**BCAST (`0x03`)** — organizer broadcast, `dst_id = BROADCAST_ID`, **`payload_len` 3..394** so the frame
still fits 512 bytes at hop 2 (`38 + 16 + 394 + 64 = 512`). Unknown `kind` → drop.

| Offset in payload | Size | Type | Field |
|---|---|---|---|
| 0 | 1 | `u8` | `key_id` — which preloaded organizer key signed it (§7.2) |
| 1 | 1 | `u8` | `kind` — `0x01` alert text, `0x02` stage update JSON |
| 2 | `payload_len − 2` | UTF-8 | body. Alert: 1..200 bytes text. Stage update: JSON object, 1..392 bytes, §5.4 |

**LOC (`0x04`, v1.3 — opt-in direct friend location, `LOW-1`)** — pairwise AEAD-encrypted coarse GPS fix,
direct 1-hop only (`max_hops = 0`, `hop_count = 0`, `flags = 0x00`, `ttl_sec` in `1..60`, default `30`,
`dst_id` = paired friend's `user_id`, NEVER `BROADCAST_ID`). `payload_len` MUST be exactly **44** bytes
(`12 B nonce || 16 B ciphertext || 16 B AES-256-GCM tag`; total frame **82** bytes). Relays MUST drop and
NEVER enqueue `LOC`. Receivers MUST NOT emit `RECEIPT` for `LOC`. Plaintext (`16` bytes, big-endian, §7.3):

| Offset in plaintext | Size | Type | Field |
|---|---|---|---|
| 0 | 4 | `i32` | `lat_e7` — latitude in `1e-7` deg (quantized to nearest `100` ≈ 1.1 m; `0` when `FLAG_STOP` set) |
| 4 | 4 | `i32` | `lon_e7` — longitude in `1e-7` deg (quantized to nearest `100`; `0` when `FLAG_STOP` set) |
| 8 | 2 | `u16` | `accuracy_dm` — horizontal accuracy in decimeters (`0..65535`; `0` when `FLAG_STOP` set) |
| 10 | 4 | `u32` | `seq` — persisted per-peer per-direction monotonic counter (`≥ 1`; replay protection across restarts, §7.3) |
| 14 | 1 | `u8` | `loc_flags` — bit 0 (`0x01`) = `FLAG_STOP` (sharing disabled / revoke; receiver MUST erase cached location immediately; MUST be the only bit set). v1.3.1 (`RADAR-3`, `docs/spec/RADAR-3.md`): bit 1 (`0x02`) = `FLAG_REQ` (sender's radar is open: receiver with sharing ON answers for 30 s); bit 2 (`0x04`) = `FLAG_NOFIX` (no coordinates in this frame: `lat_e7`/`lon_e7`/`accuracy_dm` MUST be `0`). Bits 3–7 MUST be `0`; an invalid combination or unknown bit → drop after decryption without advancing `last_rx_seq`. |
| 15 | 1 | `u8` | `reserved` — `0x00` on send, ignored on receive. |

**FRIEND_REQ (`0x05`, v1.3 — mutual add request after `v=2` QR scan, `LOW-2`)** — signed, QR-token-bound
friend request sent directly by A to B after A scans B's `v=2` QR (§8.1). **Strictly direct-only:**
`flags = 0x00`, `max_hops = 0`, `hop_count = 0` (`> 0` → drop; never relayed), `ttl_sec` in `1..600`
(default `60`), `dst_id` = B's `user_id` (NEVER `BROADCAST_ID`). `payload_len` `82..113` bytes, followed
by a 64-byte Ed25519 signature by `A.ik` (§7.4; total length `38 + payload_len + 64`, `184..215` bytes):

| Offset in payload | Size | Type | Field |
|---|---|---|---|
| 0 | 32 | `bytes[32]` | `sender_ik` — A's Ed25519 identity public key (verifies trailing 64 B signature) |
| 32 | 32 | `bytes[32]` | `sender_xpk` — A's X25519 `LOC` public key |
| 64 | 16 | `bytes[16]` | `qr_proof` — **MANDATORY** `HMAC-SHA256(key = t, msg = "linkup-freq-v1" \|\| src_id \|\| sender_ik \|\| sender_xpk \|\| msg_id)[0..16]` where `t` is B's active 16 B QR token (`&t=`). Never zero-skipped. |
| 80 | 1 | `u8` | `name_len` — `1..32` (`0` or `> 32` → drop) |
| 81 | `name_len` | UTF-8 | A's display name |

**FRIEND_ACK (`0x06`, v1.3 — SAS challenge & pairing ack, `LOW-2`)** — signed challenge/ack sent directly
by B to A upon receiving a valid `FRIEND_REQ`, carrying a fresh 16-byte CSPRNG `nonce_B` so both phones
compute the same 6-digit Short Authentication String (SAS, §7.4). **Strictly direct-only:** `flags = 0x00`,
`max_hops = 0`, `hop_count = 0` (`> 0` → drop; never relayed), `ttl_sec` in `1..60` (default `30`),
`dst_id` = A's `user_id` (NEVER `BROADCAST_ID`). `payload_len` exactly **`40`** bytes, followed by a
64-byte Ed25519 signature by `B.ik` (total length **`142`** bytes):

| Offset in payload | Size | Type | Field |
|---|---|---|---|
| 0 | 8 | `bytes[8]` | `req_msg_id` — `msg_id` of the `FRIEND_REQ` being answered |
| 8 | 16 | `bytes[16]` | `nonce_B` — fresh 16-byte CSPRNG nonce chosen by B for SAS derivation |
| 24 | 16 | `bytes[16]` | `ack_proof` — **MANDATORY** `HMAC-SHA256(key = t, msg = "linkup-fack-v1" \|\| src_id \|\| dst_id \|\| req_msg_id \|\| nonce_B \|\| msg_id)[0..16]` |

**FRIEND_CONFIRM (`0x07`, v1.3 — SAS user-verified finalization, `LOW-2`)** — signed confirmation sent
directly by A to B ONLY after A's user visually verifies that the 6-digit SAS matches B's prompt and taps
Confirm. **Strictly direct-only:** `flags = 0x00`, `max_hops = 0`, `hop_count = 0`, `ttl_sec` in `1..60`
(default `30`), `dst_id` = B's `user_id`. `payload_len` exactly **`24`** bytes, followed by a 64-byte
Ed25519 signature by `A.ik` (total length **`126`** bytes):

| Offset in payload | Size | Type | Field |
|---|---|---|---|
| 0 | 8 | `bytes[8]` | `req_msg_id` — `msg_id` of A's original `FRIEND_REQ` |
| 8 | 16 | `bytes[16]` | `confirm_proof` — **MANDATORY** `HMAC-SHA256(key = t, msg = "linkup-fconf-v1" \|\| src_id \|\| dst_id \|\| req_msg_id \|\| nonce_B \|\| msg_id)[0..16]` |

**No auto-add, out-of-order confirm & mutual consistency:**
- On A tapping Confirm, A enters `"Pending — waiting for <B's name> to confirm..."` (NOT `"Added"` yet) and
  re-sends `FRIEND_CONFIRM` (`0x07`, fresh `msg_id` + `confirm_proof` + signature) every **2 s** until A
  receives a direct `RECEIPT` (`0x02`, `max_hops = 0`, `payload = confirm_msg_id`) from B, or until the
  **60 s timeout measured from `FRIEND_ACK`** expires (initial `FRIEND_ACK` wait timeout 30 s → `"The other
  person needs to update or scan your QR."`). A persists B ONLY on receiving B's `RECEIPT`.
- On B, if a valid `FRIEND_CONFIRM` arrives **before** B's user taps Confirm while the SAS prompt is open,
  B MUST hold it in `pending_confirm` (do NOT drop it). As soon as B's user taps Confirm (and a valid
  `FRIEND_CONFIRM` is held or arrives), B persists A, consumes token `t`, and sends `RECEIPT` (`0x02`,
  `max_hops = 0`) for that `confirm_msg_id` (and re-sends `RECEIPT` if A retries `FRIEND_CONFIRM` within
  the 60 s window). If B's **60 s timeout measured from sending `FRIEND_ACK`** expires without both confirms,
  B discards `pending_confirm`, closes the prompt, and consumes token `t`.

### 5.4 Stage update JSON (BCAST kind `0x02`, feeds the attendee widget)

```json
{"stage":"Main","act":"Band Name","next":"Other Band","queue_min":12,"crowd":3}
```

`stage` and `act` required strings; `next` optional string; `queue_min` optional integer ≥ 0;
`crowd` optional integer 0..4 (organizer's estimate; the on-device HyperLogLog count is shown next to it,
never replaces it). Unknown keys ignored. The newest `created_at` per `stage` wins.

## 6. Store-and-forward relay (max 2 relays)

### 6.1 On receiving a frame (after reassembly)

1. **Validate** header and lengths (§5). Drop on any failure.
2. **Expiry:**
   - For `MSG`, `RECEIPT`, `BCAST`, `FRIEND_REQ`, `FRIEND_ACK`, `FRIEND_CONFIRM`: `now > created_at + ttl_sec` → drop; `created_at > now + 300` → drop.
   - For `LOC` (v1.3, symmetric ±300 s offline clock skew): `created_at < now - ttl_sec - 300` or `created_at > now + 300` → drop (replay is strictly enforced by persisted monotonic `seq`, §7.3).
3. **Dedup check:** if `msg_id` is in the seen-set → drop silently. **Do not insert yet.**
4. **Signature / AEAD verification (before dedup insert & before relay):**
   - **BCAST:** verify `key_id`, `src_id` and the Ed25519 signature (§7.1). Invalid → drop, do not relay, do **not** insert `msg_id`.
   - **FRIEND_REQ (v1.3):** verify `max_hops == 0`, `hop_count == 0`, `dst_id == own user_id`, `name_len` in `1..32`, Ed25519 signature under `sender_ik`, mandatory `qr_proof` matching an active, non-expired, unused local QR token `t`, no other active pairing prompt open (rate limit: 1 prompt at a time), and if `src_id` is already paired with different `ik`/`xpk`, reject + log `drop:key_mismatch` (§7.4). Invalid → drop, do **not** insert `msg_id`.
   - **FRIEND_ACK (v1.3):** verify `max_hops == 0`, `hop_count == 0`, `dst_id == own user_id`, `payload_len == 40`, `req_msg_id` matches an active pending outbound `FRIEND_REQ` to `src_id`, Ed25519 signature under `B.ik` from the scanned QR, AND mandatory `ack_proof` under `t` from the scanned QR (§7.4). Invalid → drop, do **not** insert `msg_id`.
   - **FRIEND_CONFIRM (v1.3):** verify `max_hops == 0`, `hop_count == 0`, `dst_id == own user_id`, `payload_len == 24`, `req_msg_id` matches B's active SAS prompt (either awaiting B's user confirm or already confirmed by B) with `src_id`, Ed25519 signature under `A.ik` from `FRIEND_REQ`, AND mandatory `confirm_proof` under `t` + `nonce_B` (§7.4). Invalid → drop, do **not** insert `msg_id`.
   - **LOC (v1.3):** verify `max_hops == 0`, `hop_count == 0`, `ttl_sec` in `1..60`, `dst_id == own user_id`, `src_id` is a paired friend with an authenticated `pk` (§7.3), AES-256-GCM tag valid, and `seq > persisted_last_rx_seq[fp_recv]`. Invalid → drop silently, do **not** relay, do **not** insert `msg_id`.
5. **Dedup & replay-cache insert:** only now add `msg_id` to the seen-set (persisted across restarts & friend deletions until `created_at + ttl_sec + 300`; cap 4096, evict earliest-expiring first). Every frame a device originates is inserted when created.
6. **Deliver** if `dst_id == own user_id` (MSG/RECEIPT/LOC/FRIEND_REQ/FRIEND_ACK/FRIEND_CONFIRM) or `dst_id == BROADCAST_ID` (BCAST).
   For MSG with `NEEDS_RECEIPT`, emit a RECEIPT. A BCAST is both delivered and relayed. For valid LOC, persist
   `last_rx_seq[fp_recv] = seq` and update in-memory peer location (or erase immediately if `FLAG_STOP` is set);
   NEVER write coordinates to disk or logs. For valid `FRIEND_REQ`, send `FRIEND_ACK` with `nonce_B` and display
   the 6-digit SAS prompt (60 s timeout from `FRIEND_ACK`; 1 prompt per token; consume `t` on Confirm, Decline,
   or timeout). For valid `FRIEND_ACK`, display the 6-digit SAS on A (60 s timeout from `FRIEND_ACK`); on A
   confirm, show `"Pending"` and send `FRIEND_CONFIRM` every 2 s until B's `RECEIPT` (`0x02`, `max_hops = 0`)
   arrives, then persist B. For valid `FRIEND_CONFIRM`, if B's prompt is still open, hold as `pending_confirm`;
   once B's user also confirms, persist A, consume `t`, and emit `RECEIPT` (`0x02`, `max_hops = 0`).
7. **Relay** if `type` is in `{MSG, RECEIPT, BCAST}`, `dst_id != own user_id`, and `hop_count < max_hops`:
   - insert own `user_id` at offset `38 + 8·hop_count` (end of the current trace), then `hop_count += 1`;
   - do not change anything else (the BCAST signature stays valid, §7.1);
   - put it in the outbound queue.
8. A device MUST NOT relay a frame whose `src_id` or Hop Trace already contains its own `user_id`.

### 6.2 Outbound queue

- Holds originated and relayed frames until expiry. Cap 256 frames; when full drop the frame expiring
  soonest.
- Each queued frame keeps an in-memory `sent_to` set of peer `user_id`s.
- A frame is **eligible** for peer P when: P not in `sent_to`, P ≠ `src_id`, P not in the Hop Trace, and,
  if `hop_count == max_hops` (it can travel no further) and it is not BCAST, P == `dst_id`.
- On every connection to P, write the eligible frames, `dst_id == P` first. Add P to `sent_to` when the
  write response for the frame's **last chunk** arrives.
- A frame stays queued (another peer may be a better path) until it expires or, for MSG, until its RECEIPT
  is seen. `sent_to` prevents resending it to the same peer, so the queue for a peer does drain.
- **Local relay policy (TE-1, informative).** Relayed frames MAY be limited by local policy. Examples:
  - suppressing a relay copy after duplicate receptions;
  - a density-dependent copy budget;
  - purging a STAGE_UPDATE or HEATMAP superseded by a newer one from the same signer;
  - per-source queue quotas;
  - never evicting an own frame for a relayed one;
  - ranking connection targets.

  Such a policy MUST NOT:
  - change any byte on the air;
  - stop offering a queued frame to its `dst_id`;
  - stop offering a frame this phone originated to any eligible peer.

  Queue rules may still drop a superseded frame or one over a quota.

  Phones with and without a local policy interoperate unchanged. Defaults and evidence:
  `docs/research/relay-sim-results.md`; iOS: `RelayPolicy.swift`.

### 6.3 Hop Trace display

Receiver shows `src → trace[0] → trace[1] → me`, resolving `user_id`s to display names where paired or
seen via `IDENTITY`, otherwise the first 4 bytes in hex. Example: `Alex → b2b2b2b2 → me`.

## 7. Organizer broadcast signatures

### 7.1 Algorithm and signed bytes

- **Ed25519 (RFC 8032), pure, no prehash, no context.** 32-byte public key, 64-byte signature.
- **Signed bytes = the 38-byte header with `hop_count` (offset 3) set to `0x00`, followed by the payload.**
  Hop Trace and the signature itself are excluded, so relays can append to the trace without invalidating it.
- Verification MUST also check `src_id == first 8 bytes of SHA-256(public_key for key_id)`.
- Android: BouncyCastle `Ed25519Signer` or Tink. iOS: CryptoKit `Curve25519.Signing.PublicKey.isValidSignature`.
  CryptoKit's own signatures are randomized; verification of deterministic RFC 8032 signatures still works,
  so fixtures use deterministic signatures.

### 7.2 Key preload

- The app ships with a table `key_id (u8) → public_key (32 B)` in a bundled file
  `org_keys.json`: `[{"key_id":1,"pk":"<64 hex chars>","label":"..."}]`. Max 8 keys.
- A key MAY also be added by scanning an organizer QR (§8.2) before the festival. No over-the-air key
  updates in v1.
- **Test key `key_id = 1` (TEST ONLY, public RFC 8032 test vector 1, never ship to production):**
  - secret `9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60`
  - public `d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a`
  - `org_src_id` `21fe31dfa154a261`

### 7.3 Key Scheme & Direct Friend Location Encryption (`LOC`, `0x04`, v1.3)

- **Key scheme (explicit, separate keys):** Every device generates two separate persistent keypairs locally
  at first launch, stored in iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) / Android
  Keystore-backed storage:
  1. **Ed25519 identity keypair (`ik`, 32 B public):** signs `FRIEND_REQ` (`0x05`) and `FRIEND_ACK` (`0x06`).
  2. **X25519 location keypair (`pk`, 32 B public):** derives pairwise `LOC` (`0x04`) AEAD keys.
  Both public keys (`&pk=` and `&ik=`) are bound together in the device's `v=2` QR URI (§8.1). Rotating
  either key requires generating a new keypair and re-scanning the new QR.
- **Key authentication (binding):** A peer's `pk` is authenticated **only** via a physical QR scan (`v=2`
  QR `&pk=` directly, or `sender_xpk` inside a `FRIEND_REQ` whose mandatory `qr_proof` was authenticated
  by B's local QR token `t` AND explicitly accepted by B). Unauthenticated BLE keys MUST NEVER be accepted.
- **Pairwise directional key derivation (`X25519 + HKDF-SHA256`, RFC 7748 / RFC 5869):**
  - `shared = X25519(my_priv, peer_pub)` (32 bytes; reject all-zero shared secret)
  - `salt = min_lex(src_id, dst_id) || max_lex(src_id, dst_id)` (16 bytes, lexicographical byte order)
  - `info = "linkup-loc-v1" || src_id || dst_id` (29 bytes, ASCII prefix + directional IDs)
  - `K_send = HKDF-SHA256(ikm = shared, salt = salt, info = info, L = 32)`
  - `fp_send = SHA-256(K_send)[0..8]` (key fingerprint for sequence counter scoping)
- **AEAD (`AES-256-GCM`, NIST SP 800-38D):**
  - `nonce`: 12 bytes from CSPRNG per frame (never reused under the same `K_send`).
  - `AAD`: the exact 38-byte frame header (`version..payload_len`), binding `src_id`, `dst_id`, `msg_id`,
    `created_at`, `ttl_sec`, `max_hops = 0`, and `type = 0x04`.
  - Wire payload (44 B): `nonce (12 B) || ciphertext (16 B) || gcm_tag (16 B)`.
- **Replay protection across restarts (binding):** Sequence counters MUST be keyed by the derived key
  fingerprint (`next_tx_seq[fp_send]` starting at `1`, `last_rx_seq[fp_recv]` starting at `0`) and
  **MUST share the same storage lifetime as `user_id` / `ik` / `pk`** (iOS Keychain — note Keychain items
  survive app reinstall on iOS, so storing `seq` alongside keys prevents post-reinstall nonce/seq resets;
  Android Keystore-backed storage). Sender MUST persist the incremented `next_tx_seq[fp_send]` **before**
  transmitting the frame. Receiver drops any `LOC` with `seq <= last_rx_seq[fp_recv]`. Key rotation
  produces a new `K_send`/`K_recv` and therefore a new fingerprint, cleanly resetting counters on both sides.
- **Clock skew:** Receiver accepts `created_at` in `[now - ttl_sec - 300, now + 300]` (symmetric ±300 s
  offline skew; replay is blocked by persisted `seq`).
- **Threat model & known privacy limitations (explicit v1.3 acceptance):**
  - **No forward secrecy (static X25519 keys):** Compromise of a device's static X25519 private key allows
    decrypting previously recorded `LOC` ciphertexts for that peer; explicitly accepted for coarse (~1.1 m),
    opt-in, ephemeral festival location sharing and mitigated by **key rotation on re-pair** (new QR).
  - **Cleartext header metadata & static key linkability:** Frame header `src_id` and `dst_id` (and `ik`/`pk`
    during `v=2` pairing) travel in cleartext over BLE, so a passive observer can link a device's static ID
    and see that `src_id` sent a `LOC` frame to `dst_id` (coordinates, accuracy, and `FLAG_STOP` remain
    strictly encrypted inside the AEAD payload).
  - Consent & hygiene: OFF by default, foreground-only GPS, 15-minute auto-expiry, immediate `FLAG_STOP` +
    RAM purge on toggle-off/unpair/background, and **zero coordinates ever written to `LOG-v1`, `logcat`,
    `os_log`, `transportLogs`, or persistent storage**.
- **Bearing & distance math (`core/signal/` parity):** Great-circle initial bearing
  `θ = atan2(sin(Δλ)·cos(φ₂), cos(φ₁)·sin(φ₂) − sin(φ₁)·cos(φ₂)·cos(Δλ))` normalized to `[0°, 360°)`;
  relative arrow angle `α = (θ − compass_heading_deg + 360) mod 360`; Haversine distance (`R = 6371000 m`).
  Canonical AEAD & bearing test vectors live in `fixtures/ble-v1.3.json`.

### 7.4 Mutual Friend-Request, SAS & Confirmation Protocol (`0x05`, `0x06`, `0x07`, v1.3)

- **Algorithm:** Ed25519 (RFC 8032), pure, no prehash, no context — identical to §7.1.
- **Signed bytes:** `(38-byte header with hop_count = 0x00) || payload`.
- **Pairing token (`t`):** B generates a fresh 16-byte CSPRNG token `t` every time B's QR is displayed.
  `t` expires after **10 minutes (600 s)**, allows **at most 1 prompt**, and is **consumed on ANY decision
  (Confirm, Decline, or timeout)**. B persists consumed `SHA-256(t)` entries and seen `FRIEND_REQ` `msg_id`s
  until expiry (surviving app restarts and friend deletions).
- **Anti-MITM 6-digit Short Authentication String (SAS, keeps 1-scan UX):** Because `t` is optically visible
  in B's QR, an attacker M who photographs B's QR could send a spoofed `FRIEND_REQ` with `src_id = A` and
  M's own keys. Both phones defeat this by deriving and visually comparing a 6-digit SAS using B's fresh
  `nonce_B` from `FRIEND_ACK`:
  ```
  sas_bytes = HKDF-SHA256(
      ikm  = t || A.ik || B.ik || A.xpk || B.xpk || nonce_B,
      salt = min_lex(A.user_id, B.user_id) || max_lex(A.user_id, B.user_id),
      info = "linkup-sas-v1",
      L    = 4
  )
  sas_code = u32_be(sas_bytes) % 1_000_000   // 6 zero-padded decimal digits, e.g. "042819"
  ```
- **Mandatory QR-bound proofs:**
  - `FRIEND_REQ` (`0x05`): `qr_proof = HMAC-SHA256(key = t, msg = "linkup-freq-v1" || A.user_id || A.ik || A.xpk || req_msg_id)[0..16]`.
  - `FRIEND_ACK` (`0x06`): `ack_proof = HMAC-SHA256(key = t, msg = "linkup-fack-v1" || B.user_id || A.user_id || req_msg_id || nonce_B || ack_msg_id)[0..16]`.
  - `FRIEND_CONFIRM` (`0x07`): `confirm_proof = HMAC-SHA256(key = t, msg = "linkup-fconf-v1" || A.user_id || B.user_id || req_msg_id || nonce_B || confirm_msg_id)[0..16]`.
- **Confirmation UX, spam, out-of-order confirm & key-overwrite protection:**
  - Rate limit: B allows **at most 1 active pairing prompt** at a time (concurrent `FRIEND_REQ`s are dropped
    with `drop:prompt_busy`).
  - Existing-friend protection & recovery: if `src_id` is already a paired friend with **different** `ik` or
    `xpk`, B MUST reject and log `drop:key_mismatch` (never silently overwrite; recovery: delete the friend
    and re-pair, or scan their new `v=2` QR directly). A legacy `v=1` friend (stored with no `ik`/`xpk`)
    who sends a valid `FRIEND_REQ` is treated as a **key upgrade ONLY after completing the full 6-digit SAS
    prompt and `FRIEND_CONFIRM`**.
  - B displays `"<name> (fp xxxxxxxx) wants to add you. Compare the code with the phone of the person in front of you: 123456"`
    where `xxxxxxxx = SHA-256(A.ik)[0..4]` (≥ 32 bits, 8 lowercase hex chars), with a **60 s timeout measured
    from sending `FRIEND_ACK`** (on timeout: close prompt, discard `pending_confirm`, consume `t`).
  - A displays `"Compare the code with the phone of the person in front of you: 123456"` with a **60 s
    timeout measured from `FRIEND_ACK`**; on A confirm, A shows `"Pending"` (not `"Added"`) and re-sends
    `FRIEND_CONFIRM` (`0x07`) every 2 s until B replies with `RECEIPT` (`0x02`, `max_hops = 0`). If
    `FRIEND_CONFIRM` reaches B before B taps Confirm, B holds it as `pending_confirm` and immediately
    persists A + sends `RECEIPT` once B confirms. A persists B ONLY upon receiving that `RECEIPT`.

## 8. QR payloads

Both are URIs; parameters are case-sensitive; hex is lowercase. Percent-encoding per RFC 3986: space is
`%20`, never `+`.

### 8.1 Friend pairing (`v=1` legacy & `v=2` v1.3)

```
# v=1 (legacy v1.2 — manual mutual scan fallback, no 0x05/0x06/0x07)
linkup://pair?v=1&id=<16 hex chars user_id>&n=<display name, percent-encoded UTF-8>

# v=2 (v1.3 — signals FRIEND_REQ 0x05 / FRIEND_ACK 0x06 / FRIEND_CONFIRM 0x07 + LOC 0x04 capability)
linkup://pair?v=2&id=<16 hex chars user_id>&n=<display name, percent-encoded UTF-8>&pk=<43-char b64url 32B X25519>&ik=<43-char b64url 32B Ed25519>&t=<22-char b64url 16B token>
```

- `pk` (`43` unpadded base64url chars → 32 B X25519), `ik` (`43` unpadded base64url chars → 32 B Ed25519),
  and `t` (`22` unpadded base64url chars → 16 B rotating 10-min single-use token) are **all required** when
  `v=2` (missing/malformed → reject URI).
- Capability negotiation & legacy interop:
  - v1.3 apps default to showing `v=2` QR AND offer an `"Older version (v1 QR)"` toggle so a v1.2 peer can
    still scan and pair manually.
  - A v1.2 peer scanning a `v=2` QR rejects the unknown `v` with a clear visible error (§8.2), prompting
    the sender to toggle `"Older version (v1 QR)"`.
  - A v1.3 peer scanning a `v=1` QR falls back to manual v1.2 pairing (adds locally without sending `0x05`).
  - Unknown `v` (`!= 1` and `!= 2`) → reject with a visible error.
- Re-scanning a friend's rotated `v=2` QR updates `pk`/`ik` and automatically resets `LOC` sequence
  counters via the new key fingerprint (§7.3).
- MSG is only composed to paired friends; relaying does not require pairing.

### 8.2 Organizer key

```
linkup://org?v=1&kid=<key_id decimal>&pk=<64 hex chars>&l=<label, percent-encoded>
```

Unknown `v` → reject with a visible error.

## 9. Worked hex examples

Identities used: A `a1a1a1a1a1a1a1a1`, B `b2b2b2b2b2b2b2b2`, C `c3c3c3c3c3c3c3c3`.
`created_at = 1797064800` (`6b 1d 08 60`, 2026-12-12T08:40:00Z). Regenerate with
`python3 docs/spec_examples.py` (no dependencies; it self-checks Ed25519 against RFC 8032 test 1).

### 9.1 MSG A → C, at origin (42 bytes)

```
01 01 01 00 02 00 01 02 03 04 05 06 07 08 6b 1d 08 60 0e 10
a1 a1 a1 a1 a1 a1 a1 a1 c3 c3 c3 c3 c3 c3 c3 c3 00 04 68 69
20 43
```

version 1 · MSG · NEEDS_RECEIPT · hop 0 · max 2 · msg_id `0102…08` · ttl 3600 (`0e10`) · src A · dst C ·
len 4 · `"hi C"`.

### 9.2 Same MSG after relay by B (50 bytes)

```
01 01 01 01 02 00 01 02 03 04 05 06 07 08 6b 1d 08 60 0e 10
a1 a1 a1 a1 a1 a1 a1 a1 c3 c3 c3 c3 c3 c3 c3 c3 00 04 b2 b2
b2 b2 b2 b2 b2 b2 68 69 20 43
```

Only differences from 9.1: offset 3 `hop_count` `00 → 01`, and B's `user_id` inserted at offset 38.
C displays `A → b2b2b2b2 → me`.

### 9.3 RECEIPT C → A (46 bytes)

```
01 02 00 00 02 00 11 12 13 14 15 16 17 18 6b 1d 08 65 0e 10
c3 c3 c3 c3 c3 c3 c3 c3 a1 a1 a1 a1 a1 a1 a1 a1 00 08 01 02
03 04 05 06 07 08
```

New msg_id `1112…18`, created 5 s later, payload = acknowledged msg_id `0102…08`.

### 9.4 BCAST signed with test key 1, at origin (129 bytes)

```
01 03 00 00 02 00 0b 0b 0b 0b 0b 0b 0b 0b 6b 1d 08 60 07 08
21 fe 31 df a1 54 a2 61 ff ff ff ff ff ff ff ff 00 1b 01 01
4d 61 69 6e 20 73 74 61 67 65 20 64 65 6c 61 79 65 64 20 31
35 20 6d 69 6e ce 44 49 99 75 b6 e5 a5 7e ff 07 da 02 fd 09
a7 9e 75 e9 d0 f6 cb 1f 3d 65 ad ef 9b 7e 81 47 91 c8 81 e7
7f 68 08 30 b1 c6 7e 4d 37 05 64 8d ed 3d 31 5e 4d f5 a1 a0
1c 4b 7c 0d 7d a5 4e 55 07
```

ttl 1800 (`0708`) · src `org_src_id` · dst BROADCAST · len 27 (`001b`) · key_id 1 · kind 1 alert ·
`"Main stage delayed 15 min"` · 64-byte signature from `ce 44 49 …` to `… 4e 55 07`.

Signed bytes (header with hop_count 0, then payload):

```
0103000002000b0b0b0b0b0b0b0b6b1d0860070821fe31dfa154a261ffffffffffffffff001b
01014d61696e2073746167652064656c61796564203135206d696e
```

### 9.5 Same BCAST after relay by B (137 bytes)

```
01 03 00 01 02 00 0b 0b 0b 0b 0b 0b 0b 0b 6b 1d 08 60 07 08
21 fe 31 df a1 54 a2 61 ff ff ff ff ff ff ff ff 00 1b b2 b2
b2 b2 b2 b2 b2 b2 01 01 4d 61 69 6e 20 73 74 61 67 65 20 64
65 6c 61 79 65 64 20 31 35 20 6d 69 6e ce 44 49 99 75 b6 e5
a5 7e ff 07 da 02 fd 09 a7 9e 75 e9 d0 f6 cb 1f 3d 65 ad ef
9b 7e 81 47 91 c8 81 e7 7f 68 08 30 b1 c6 7e 4d 37 05 64 8d
ed 3d 31 5e 4d f5 a1 a0 1c 4b 7c 0d 7d a5 4e 55 07
```

Signature bytes unchanged; signed bytes identical to 9.4, so it still verifies.

### 9.6 `IDENTITY` value for A, name `"Alex!"` (14 bytes)

```
a1 a1 a1 a1 a1 a1 a1 a1 05 41 6c 65 78 21
```

### 9.7 Example 9.2 chunked at MTU 23 (W = 20, 16 frame bytes per chunk, frame_seq 7)

```
00 07 00 04 01 01 01 01 02 00 01 02 03 04 05 06 07 08 6b 1d
00 07 01 04 08 60 0e 10 a1 a1 a1 a1 a1 a1 a1 a1 c3 c3 c3 c3
00 07 02 04 c3 c3 c3 c3 00 04 b2 b2 b2 b2 b2 b2 b2 b2 68 69
00 07 03 04 20 43
```

## 10. Negative cases every implementation MUST drop

The fixtures task derives one canonical vector per row from §9.

| Case | Why dropped |
|---|---|
| `version = 0x02` | §5.1 unknown version |
| `max_hops = 3` | §5.1 over the v1 relay limit |
| `hop_count = 3, max_hops = 2` | §5.2 hop_count > max_hops |
| `payload_len` one more than actual | §5.2 length mismatch |
| 9.1 received a second time | §6.1 dedup |
| 9.1 with `now = created_at + 3601` | §6.1 expired |
| 9.4 with one payload byte flipped | §7 bad signature, also not relayed |
| 9.4 with `key_id = 2` (unknown) | §7.2 unknown key |
| 9.4 with `src_id` altered | §7.1 src_id ≠ SHA-256(pk)[0..8] |
| 9.1 with `ttl_sec = 0` or `21601` | §5.1 ttl range |
| 9.1 with `created_at = now + 301` | §6.1 clock skew |
| 9.1 with `dst_id = BROADCAST_ID` | §5.1 BROADCAST_ID only for BCAST |
| 9.4 with `dst_id` = a user_id | §5.1 BCAST must be broadcast |
| 9.4 with `payload_len` 395 (any content) | §5.3 BCAST cap |
| 9.4 with `kind = 0x03` | §5.3 unknown kind |
| forged 9.4 (bad sig, same `msg_id`), then real 9.4 | forged dropped; real one MUST still be accepted (§6.1 steps 3–5) |
| `LOC` (`0x04`) with `max_hops = 1` or `hop_count = 1` | §5.3 `LOC` is strictly direct-only (`max_hops = 0`, `hop_count = 0`) |
| `LOC` (`0x04`) with `ttl_sec = 61` or `payload_len != 44` | §5.3 `LOC` TTL cap (`1..60`) and fixed 44-byte AEAD payload |
| `LOC` (`0x04`) with `created_at < now - ttl_sec - 300` | §6.1 / §7.3 expired beyond symmetric 300 s clock skew |
| `LOC` (`0x04`) with 1-bit flipped ciphertext/tag/header or wrong key | §7.3 AES-256-GCM tag / AAD failure; dropped silently before dedup |
| `LOC` (`0x04`) with `seq <= last_rx_seq[fp_recv]` (incl. after restart) | §7.3 persisted key-fingerprint monotonic replay check |
| `LOC` (`0x04`) from friend without authenticated `pk` | §7.3 `pk` authenticated ONLY via QR / SAS-confirmed `FRIEND_REQ` |
| `LOC` (`0x04`) with `loc_flags` bit 3–7 set, `FLAG_STOP` with another bit, or `FLAG_STOP`/`FLAG_NOFIX` with non-zero coordinates (v1.3.1) | §5.3 `loc_flags` rules; drop without advancing `last_rx_seq` (`core/radar/traces/radar3_vectors.json` `plaintext_errors`, `aead_drop`) |
| `FRIEND_REQ` (`0x05`) with `max_hops = 1` or `hop_count = 1` | §5.3 `FRIEND_REQ` is strictly direct-only (`max_hops = 0`) |
| `FRIEND_REQ` (`0x05`) with bad Ed25519 signature or expired header | §6.1 / §7.4 NEVER prompt/add without valid signature & fresh header |
| `FRIEND_REQ` (`0x05`) with bad/missing `qr_proof` or expired/used token `t` | §7.4 mandatory HMAC-SHA256 proof against active single-use QR token |
| `FRIEND_REQ` (`0x05`) for existing friend with different `ik`/`xpk` | §7.4 reject + log `drop:key_mismatch` (no silent key overwrite) |
| `FRIEND_REQ` (`0x05`) with `dst_id = BROADCAST_ID` or `name_len = 0` | §5.1 / §5.3 unicast-only & valid display name required |
| `FRIEND_ACK` (`0x06`) with forged Ed25519 signature or bad `ack_proof` | §7.4 A MUST verify `B.ik` + `t` from scanned QR |
| `FRIEND_ACK` (`0x06`) with `max_hops = 1` or mismatched `req_msg_id` | §5.3 / §7.4 direct-only & must match active pending request |
| `FRIEND_CONFIRM` (`0x07`) with forged sig, bad `confirm_proof`, or `max_hops = 1` | §7.4 B persists A ONLY after valid SAS-confirmed `FRIEND_CONFIRM` |
| SAS mismatch (MITM substitutes keys for same `t`, `nonce_B`) | §7.4 6-digit SAS differs → user declines & consumes token `t` |

## 11. Resolved questions (v1.1)

1. **`max_hops = 2` for every type** (3 radio hops), including BCAST. Respects the no-mesh cut. Agreed by QA
   and iOS.
2. **Sender-is-central** kept, made safe by `sent_to` (§6.2) and the disconnect/cooldown rule (§3.3).
3. **±300 s clock skew** kept; QA syncs demo phone clocks before the demo.

## 12. Changelog

- **v1.3.1** (`SPEC_CHANGE` for `RADAR-3` `932ebc1a`, approved by `alex-claude` #4087; additive, no `LOC` implementation was on main; §9 hex and every `fixtures/ble-v1.3.json` vector unchanged):
  `LOC` `loc_flags` bit 1 `FLAG_REQ` and bit 2 `FLAG_NOFIX`, `FLAG_STOP` must stand alone, invalid flags dropped after decryption (§5.3, §10).
  Radar-only application profile (when to send, 5 s rate, 30 s request window and receive TTL, default-OFF toggle) in `docs/spec/RADAR-3.md`;
  vectors in `core/radar/traces/radar3_vectors.json` (`node core/radar/gen_radar3.mjs --check`).
- **v1.3** (`SPEC_CHANGE` for `LOW-1` `1956db39` + `LOW-2` `5ddf4461`, incorporating `#1089` + `#1390` + `#1456` security reviews; §9 v1.2 hex unchanged):
  added `LOC` (`0x04`) direct-only (`max_hops = 0`, `ttl_sec 1..60`, symmetric ±300 s clock skew) pairwise AEAD-encrypted (`X25519 + HKDF-SHA256 + AES-256-GCM`, 12 B CSPRNG nonce, key-fingerprint `seq` persisted alongside keys before send, `FLAG_STOP` revoke, zero coordinate logging) (§5.1, §5.3, §6.1, §7.3);
  added direct-only (`max_hops = 0`) `FRIEND_REQ` (`0x05`) → `FRIEND_ACK` (`0x06`, `nonce_B`) → 6-digit HKDF SAS visual compare (≥ 32-bit `fp`, 1 prompt per token, consumed on accept/decline/timeout, 60 s timeout from ACK, existing-friend key-mismatch reject) → `FRIEND_CONFIRM` (`0x07`) mutual pairing protocol with mandatory 16 B HMAC-SHA256 proofs and persisted replay cache (§5.1, §5.3, §6.1, §7.4);
  added `linkup://pair?v=2` QR URI (`&pk=`, `&ik=`, `&t=`) with `"Older version (v1 QR)"` toggle for v1.2 interop (§8.1);
  added v1.3 negative cases (§10) and fully verified positive + negative + SAS mismatch test vectors in `fixtures/ble-v1.3.json`.
- **v1.2** (Android review by rares-gemini; §9 hex unchanged): `W = min(mtu − 3, 512)` on Android for the
  Android 14+ MTU 517 case, `connectGatt` with `TRANSPORT_LE` (§3.3); no device name in the primary
  advertisement (§3.1).
- **v1.1** (review by ania-gemini, cleo-gemini; §9 hex unchanged):
  iOS write size from `.withoutResponse` (§3.3); dedup insert only after BCAST verification (§6.1);
  `sent_to` per frame + disconnect/cooldown to stop resend loops (§3.3, §6.2); BCAST `payload_len` 3..394,
  stage JSON 1..392, unknown kind dropped, `dst_id`/`src_id` rules (§5.1, §5.3); background iOS discovery
  dropped from v1 (§3.1); `IDENTITY` read offset + RPA note (§3.2); chunks < 5 B dropped (§4); RFC 3986
  `%20` in QR (§8); timestamp comment fixed to 08:40:00Z; 7 new negative cases (§10).
- **v1.0** initial (`282107f`).

---

## Appendix R — `RANGE` (`0x08`), authenticated UWB token exchange — **DRAFT, NOT NORMATIVE**

Status: **DRAFT** for task `d57b47c1` (RADAR-UWB-1 step 1; research `docs/research/radar-precision-2026-12-13.md`
RC8/F5). This is a wire + crypto change: nothing in this appendix may be implemented, sent or accepted until
`alex-claude` and the human lead approve it and it is moved into §5/§7 with a version bump and a
`SPEC_CHANGE` to `@all`. Until then §5.1 is unchanged: type `0x08` is "Other → drop" on every platform.
Reviews so far: security/crypto by teodor-mistral (bus 8256: R1–R7 folded in, R8–R10 in Q1–Q3; re-review
8335: F1–F9 folded in). Still pending: ania-gemini on-device feasibility (token size vs the 420 B cap, NI
session rules), then alex-claude + the human lead (Q1–Q3).

Reference codec + vectors: `core/ranging/ranging.mjs`, `core/ranging/traces/ranging_vectors.json`
(`node core/ranging/gen_ranging.mjs --check`, `node --test core/ranging/ranging.test.mjs`): `frames`
(accept / reject), `sender_refuses`, `initiator`, `responder`, `cross_type`, `zero_shared`, `hkdf_labels`.

### R.1 Purpose and scope

- Let two **paired iPhones** run an Apple Nearby Interaction (NI) peer session from **Find**, so the radar gets
  UWB distance (and direction where the hardware gives it). Today the code exists but is inert because there is
  no authenticated way to swap `NIDiscoveryToken`s (`AppState` builds `RadarUWBCoordinator` with `exchange: nil`).
- `RANGE` is the `AuthenticatedRangingExchange` transport: an `NIDiscoveryToken` archived with
  `NSKeyedArchiver(requiringSecureCoding: true)`, sealed with a per-friend key derived from the existing LOC
  X25519 keys (§7.3). The token is opaque bytes to the wire, core and Android.
- Out of scope: Android ↔ iPhone ranging, Android ↔ Android, accessory UWB, camera assistance (stays **OFF**
  until a human-lead decision), relaying, NET.

### R.2 Frame rules (header, §5.1)

| Field | Rule |
|---|---|
| `type` | `0x08` `RANGE` |
| `flags` | `0x00`, else drop (reference error `header_flags`). |
| `hop_count` / `max_hops` | `0` / `0`. Anything else → drop. Relays MUST drop and NEVER enqueue `RANGE`. |
| `ttl_sec` | `1..30`, default `15`. |
| `src_id` / `dst_id` | sender / a paired friend whose `pk` was authenticated by QR (§7.3). Never `BROADCAST_ID`. `src_id == dst_id` → drop. A `src_id` that is not such a paired friend → drop (no key to try). |
| `payload_len` | `54..474` = `12 B nonce || plaintext (26 + token_len) || 16 B GCM tag`; frame ≤ 512 B. |
| signature | none (AEAD authenticates the pair). No `RECEIPT` for `RANGE`. |

Frame length MUST equal `38 + payload_len`. Link-layer chunking (§4) carries it like any other frame.

### R.3 Keys and AEAD

- `shared = X25519(my_priv, peer_pub)` (the LOC keys, §7.3); an all-zero `shared` MUST be rejected before
  HKDF (the core reference now checks it explicitly in both `deriveRangeKey` and `deriveLocKey`).
- The receiver derives the key from the **frame's `src_id`**: it looks up the paired friend with that `user_id`
  and uses that friend's authenticated `pk`. Because the whole header (with `src_id`) is the AAD, a paired
  friend A cannot forge a frame claiming to be friend C: A does not know `X25519(C_priv, B_pub)`. This is why
  `RANGE` needs no Ed25519 signature; do not add one.
- `K_rng = HKDF-SHA256(ikm = shared, salt = min_lex(src,dst) || max_lex(src,dst), info = "linkup-rng-v1" || src_id || dst_id, L = 32)`;
  `fp_rng = SHA-256(K_rng)[0..8]`. A separate label from LOC (`linkup-loc-v1`) and NET (`linkup-netloc-v1`), so
  each key has its own nonce space and counters, and a `RANGE` frame can never be opened as `LOC` (vectors
  `loc_key_cannot_open`, `type_changed_to_loc`).
- `AES-256-GCM`, 12-byte CSPRNG nonce per frame, `AAD` = the 38-byte header (binds `type = 0x08`, ids, `msg_id`,
  `created_at`, `ttl_sec`, `max_hops = 0`, `payload_len`). The nonce is sent but is **not** part of the AAD, as
  in LOC: GCM already authenticates it (a changed nonce fails the tag). Ports must not "add" it to the AAD.
- Replay: `seq` (plaintext) with `next_tx_seq[fp_rng]` / `last_rx_seq[fp_rng]`, same persistence rules as LOC
  (stored with `user_id`/`ik`/`pk`; sender persists the increment before sending). Receiver drops
  `seq ≤ last_rx_seq` and advances it (persisting `nextLastRxSeq` = the frame's `seq`, returned by
  `openRange`) only for a frame that passed every check, before acting on it. **Cold start:** when
  `last_rx_seq[fp_rng]` is unknown (fresh install, wiped storage) it starts at `0`, and the clock window
  below is then the only replay bound. A new key (re-pair) changes `fp_rng` and resets both counters.
- Clock: `created_at` in `[now − ttl_sec − 30, now + 30]`. Deliberately narrower than LOC's ±300 s (§7.3):
  LOC is stored and relayed, `RANGE` is direct-only with `ttl_sec ≤ 30`, so a wide window would only widen
  the replay surface.

### R.4 Plaintext (big-endian)

| Offset | Size | Type | Field |
|---|---|---|---|
| 0 | 1 | `u8` | `kind` — `0x01` REQ, `0x02` RSP, `0x03` STOP. Other → drop. |
| 1 | 1 | `u8` | `mode` — `0x01` `apple-ni-peer`. Other → drop. |
| 2 | 1 | `u8` | `rng_flags` — bit 0 `ACCEPT` (RSP only), bit 1 `DIRECTION` (sender's NI reports `supportsDirectionMeasurement`; informative). Bits 2–7 MUST be 0, else drop. |
| 3 | 1 | `u8` | `reserved` — MUST be `0x00`, else drop. |
| 4 | 4 | `u32` | `seq` — `≥ 1`, §R.3. |
| 8 | 16 | `bytes[16]` | `session_id` — REQ: fresh CSPRNG value; RSP / STOP: echo of the REQ's. |
| 24 | 2 | `u16` | `token_len` — `0..420`; plaintext length MUST equal `26 + token_len`. |
| 26 | `token_len` | bytes | `token` — secure-coded `NIDiscoveryToken` archive. |

Shape rules (else drop): REQ → `ACCEPT = 0`, `token_len > 0`. RSP → `ACCEPT = 1` iff `token_len > 0`.
STOP → `rng_flags = 0`, `token_len = 0`. A sender whose archived token exceeds 420 bytes MUST NOT send it
(the exchange is then reported unavailable); step 2 measures the real size on device.

### R.5 Exchange (state machine)

Initiator A (Find open for B), responder B:

1. **REQ.** A needs: B paired with authenticated `pk`, Find for B in the foreground (that is A's consent,
   as in r6 Find), `NISession.isSupported`. A creates a new `NISession`, sends `REQ(session_id S, token T_A)`
   and repeats it every **2 s** (new `msg_id` + `seq`, same `S` and `T_A`) until a RSP for `S` arrives or
   **15 s** after the first REQ (then: "UWB not available", Bluetooth/GPS radar continues).
2. **B decides** (`responderOnReq`, vectors `responder`):
   - app not in the foreground, or a REQ from A was handled less than **1 s** ago → ignore (no reply);
   - a retry of the session B already accepted for A (same `S`) → re-send the same RSP (new `msg_id` + `seq`),
     no new `NISession`;
   - no `NISession.isSupported`, or no **responder consent** for A (Q1) → `RSP(S, decline, no token)`, and B
     ends any session it had with A. Checked **before** the retry rule below, so a consent withdrawn while A
     is still retrying is never re-accepted;
   - B already runs **3** sessions with other friends → decline;
   - otherwise `RSP(S, ACCEPT, T_B)`: B creates a new `NISession` and runs it with `T_A`. A newer REQ from A
     with another `S` replaces B's session for A.
   While a session runs B shows a "UWB with <name>" indicator for the whole session, which cannot be
   dismissed while it runs.
3. **A on RSP** for its pending `S` within 15 s: ACCEPT → run NI with `T_B`; decline → stop retrying, show
   "UWB not available with <name>" once. RSP for another/unknown `S` or after 15 s → ignore
   (`initiatorOnMessage` vectors).
4. **STOP(S)** — sent once, best effort, by either side on Find close, app background, **screen lock**,
   unpair, consent withdrawal or B turning sharing OFF; the receiver invalidates its `NISession` for `S`
   (`responderStop`; background / lock ends every session). NI's own peer-lost / timeout also ends the
   session; a peer that vanished needs no STOP.
5. Tokens live only in RAM for one session; every REQ uses a fresh `NISession` (fresh token) and `S`.
   Received tokens are unarchived with `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, …)`
   (secure coding, single allowed class) only **after** AEAD and every rule above passed.

### R.6 What the radar does with it (step 2, for reference)

- UWB distance wins over RSSI and GPS for that friend (RADAR-3 precedence); badge "Precise (UWB)".
- Direction only from an NI `direction` vector (F2 rule): on 14/15 (Pro) peer sessions without camera
  assistance expect distance only → badge "distance only", `bearingKnown = false`.
- No token, `session_id`, distance or direction ever goes to LOG-v1, `os_log`, `transportLogs` or storage;
  LOG-v1 may count `range_req_tx/rx`, `range_accept`, `range_decline` (counters only).

### R.7 Threat model

| Threat | Result | Mitigation / residual |
|---|---|---|
| Unpaired attacker forges REQ/RSP | Cannot: pairwise AES-GCM key from QR-authenticated X25519 keys; unknown `src_id` → drop. | — |
| Paired friend A spoofs friend C | Cannot: the key comes from the frame's `src_id`, which is in the AAD. | No signature needed (§R.3). |
| Replay of a captured REQ/RSP/STOP | Dropped: persisted `seq`, ±30 s clock window, RSP must match a pending `S` within 15 s. | After a storage wipe (`last_rx_seq` = 0) only the ±30 s window bounds replay. |
| Low-order peer key | All-zero X25519 output rejected before HKDF. | Vector `zero_shared`. |
| Header tampering (type, ids, ttl, hops) | AEAD fails (header is AAD) or header rule drops it. | — |
| Relay / extend range | `max_hops = 0`, relays never enqueue; NI itself only ranges over a few tens of metres. | — |
| Passive observer | Sees cleartext `src_id`, `dst_id`, `type = 0x08` and length (leaks "two iPhones started UWB"), as for LOC (§7.3 linkability). Token, `session_id`, flags encrypted. | Accepted, same class as LOC. Padding is open question Q3. |
| Token as a tracking id | Token is per NI session and encrypted; never reused or stored. | — |
| Malicious paired friend | Gets precise distance (+ direction on some phones) only while B is in the foreground and has consented (Q1); B can STOP at any time; it already sees B's GPS via LOC when sharing is ON. | Responder consent rule (Q1); visible "UWB with <name>" indicator on B while a session runs. |
| DoS / battery (REQ flood) | B handles ≤ 1 REQ per friend per second, one session per friend, at most 3 sessions, foreground only, STOP on lock. | Vectors `responder`. |
| Malformed token → unarchiver attack | Only after AEAD from a paired friend; `token_len ≤ 420`; secure coding with a single class. | — |
| Key compromise | No forward secrecy (static X25519, as LOC); a leaked key lets an attacker spoof `RANGE` from that friend until re-pair. | Accepted as for LOC; re-pair rotates keys. |
| Android / old iOS builds | §5.1 already drops unknown types; relays drop it; no behaviour change. | Interop test in step 2. |

### R.8 Open questions (human lead)

Recommendations from the security review (teodor-mistral, R8–R10) are included.

- **Q1 responder consent.** Recommended: B has "Share location nearby" ON for A **and** a per-friend
  "Allow precise finding" switch in A's row, which can be OFF while GPS sharing stays ON. This is a switch,
  not a prompt at REQ time, so people are not trained to tap Allow. UWB is a different disclosure from GPS:
  it is metre-precise and, with direction, points at a person. Also recommended: the whole-session
  indicator, the cap of 3 sessions, and STOP on screen lock, all already written into §R.5. Rejected
  alternative: B must also have Find open for A (fewer sessions, but a worse experience).
- **Q2 camera assistance** (iOS 16+, ARKit, needed for direction on many 14/15 Pro peer sessions).
  Recommended: **NOT in v1**, a scope entry rather than a deferred decision. If it is ever enabled, it is
  per session, opt-in on **both** phones, with an explicit "point your camera" UI, and never automatic.
- **Q3 padding.** Recommended: no padding. The cleartext type and ids already reveal that A and B are
  ranging. If the 420-byte cap ever binds, round the plaintext length up to a multiple of 32 rather than
  padding it fully.
