# BLE-SPEC v1 — LinkUp wire contract

Status: **v1.2** (SPEC_CHANGE after QA, iOS and Android review, see §12) (task `6787c989`) · Owner: BLE/crypto contract architect
Reviewers required before dependents start: QA/interop owner, Android owner, iOS owner (`ACK` on the task thread).
After approval, any change to this file is a `SPEC_CHANGE` to `@all`. Protocol freeze after hour 14.

This document is the single source of truth for every byte that crosses the air between Android and iOS.
If code and this file disagree, this file wins and the code is the bug.

**v1 scope cuts (binding):** no general mesh routing (max 2 relays), no on-device ML, no end-to-end
encryption of user messages, no user signatures. Only organizer broadcasts are signed.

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
| 1 | 1 | `u8` | `type` | `0x01` MSG, `0x02` RECEIPT, `0x03` BCAST. Other → drop. |
| 2 | 1 | `u8` | `flags` | bit 0 `NEEDS_RECEIPT` (MSG only). Bits 1–7 MUST be 0 on send, ignored on receive. |
| 3 | 1 | `u8` | `hop_count` | Relays already traversed. `0` at origin. **Mutable** (incremented by each relay). |
| 4 | 1 | `u8` | `max_hops` | Max relays allowed. MUST be 0..2. `> 2` → drop. Default `2`. |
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
| after payload | 64 | Ed25519 signature — **BCAST only**, §7. Not counted in `payload_len`. |

Total frame length MUST equal `38 + 8·hop_count + payload_len (+ 64 if BCAST)`; any other length → drop.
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
2. **Expiry:** `now > created_at + ttl_sec` → drop. `created_at > now + 300` (clock skew allowance) → drop.
3. **Dedup check:** if `msg_id` is in the seen-set → drop silently. **Do not insert yet.**
4. **BCAST:** verify `key_id`, `src_id` and the signature (§7) **before** display and **before** relaying.
   Invalid → drop, do not relay, and do **not** insert its `msg_id` (a forged frame must not poison dedup
   for the real one).
5. **Dedup insert:** only now add `msg_id` to the seen-set. Entries live until `created_at + ttl_sec + 300`;
   cap 4096, evict the earliest-expiring first. Every frame a device originates is inserted when created.
6. **Deliver** if `dst_id == own user_id` (MSG/RECEIPT) or `dst_id == BROADCAST_ID` (BCAST). For MSG with
   `NEEDS_RECEIPT`, emit a RECEIPT. A BCAST is both delivered and relayed.
7. **Relay** if `dst_id != own user_id` and `hop_count < max_hops`:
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

## 8. QR payloads

Both are URIs; parameters are case-sensitive; hex is lowercase. Percent-encoding per RFC 3986: space is
`%20`, never `+`.

### 8.1 Friend pairing

```
linkup://pair?v=1&id=<16 hex chars user_id>&n=<display name, percent-encoded UTF-8>
```

Example: `linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21`. Pairing is mutual: each phone scans the other's
QR (or one scans and the demo pre-pairs the reverse). A paired friend is `(user_id, name)` stored locally;
MSG is only composed to paired friends; relaying does not require pairing.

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

## 11. Resolved questions (v1.1)

1. **`max_hops = 2` for every type** (3 radio hops), including BCAST. Respects the no-mesh cut. Agreed by QA
   and iOS.
2. **Sender-is-central** kept, made safe by `sent_to` (§6.2) and the disconnect/cooldown rule (§3.3).
3. **±300 s clock skew** kept; QA syncs demo phone clocks before the demo.

## 12. Changelog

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
