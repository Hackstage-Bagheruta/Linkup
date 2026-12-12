# TE-2: rotating advertisement token + bidirectional SUMMARY/OUTBOX session (BLE-SPEC v1.5)

Task: `055fdf99` (TE-2). Source: `docs/research/transport-efficiency.md` recommendations 3 and 4.
Status: **proposal + fixtures + device-spike protocol.** Review r2 (alex-gpt3): all blockers and
majors addressed. **No app implementation until the human lead approves this document.**

> **Version note:** TE-2 was requested as “v1.4”, but `LOW-6` (REPORT/VOTE/RESOLVE, BCAST kinds
> `0x03..0x05`) took v1.4 first. TE-2 is therefore **v1.5**. `HEAT-0` follows as v1.6. Version numbers
> are document labels only; no wire field depends on them.

Reference implementation and vectors:

- `core/session/session.mjs` — token ring/cache, advertisement payload, local name, SUMMARY filter.
- `core/session/gen_session.mjs` — writes / verifies `core/session/traces/session_vectors.json`.
- `core/session/session.test.mjs` — `node --test core/session/session.test.mjs`.

This document adds **optional GATT characteristics and an advertisement hint only**. It does not
change any frame byte, any BCAST kind, any signature, or the v1.3 relay rules.

---

## 1. Why

TE-0 (`docs/research/relay-sim-results.md`) shows that connections, not bytes, dominate the current
relay. At 200 nearby phones the baseline makes about **2,000 connection attempts and 11,000 frame
transfers per chat message**, 91 % of transfers are duplicates, and identity reads are a large share
of the connections. TE-1's local policy cuts the transfers; this document removes the *need* to
connect just to read `IDENTITY` and lets one connection exchange frames in **both** directions.

Expected gain with TE-1 already enabled (TE-0, 200 neighbours, baseline → `te1_l2_nothrottle`):

| Metric | Baseline | TE-1 | This proposal adds |
|---|---:|---:|---|
| Connections / MSG | 1,996 | 1,936 | One connection carries both directions (no second visit) |
| Transfers / MSG | 11,064 | 1,730 | Anti-entropy: do not push what the peer already holds |
| Identity reads | Per connection | Per connection | ≤ 1 per peer per 15-min token epoch; skipped while the token is cached |
| Median latency | 9.0 s | 4.2 s | Pull happens in the same session as the push |
| Background iPhone reachability | push-only | push-only | iPhone can pull when it connects out |

Numbers are model estimates, not measurements. The device spike in §10 is the acceptance gate. The
token is a privacy-preserving hint (CSPRNG, §2.1), so it is learned by an `IDENTITY` read and reused
for the rest of its epoch; it is not recomputable from a sniffed `src_id`.

## 2. Advertisement token (rec. 3)

The token is a **hint only**. `IDENTITY` remains authoritative; a missing, stale or unknown token
MUST never cause a frame or a peer to be dropped.

### 2.1 Generation and rotation

```
epoch = floor(unix_sec / 900)
token = 6 CSPRNG bytes, generated locally for that epoch and persisted
```

- The token is **not derived from `user_id`** (review B3). `src_id`/`dst_id` travel in the clear in
  relayed frames and in `IDENTITY`, so a derived token would let any passive sniffer with a harvested
  id list track a person across epochs without connecting. The CSPRNG token cannot be recomputed.
- It rotates every 15 minutes. **Rotate the token together with the advertising address** (restart the
  advertising set). On Android a restart does **not** guarantee that the controller picks a new
  resolvable private address (review r3); whether the address actually changed is a device-validated
  privacy property, not an unconditional MUST. The token is CSPRNG, so even if the address does not
  rotate, an observer still cannot recompute it from a harvested `user_id`; it can only link the two
  epochs by the unchanged MAC. Spike S6 measures this.
- A receiver learns `token -> user_id` by reading `IDENTITY` on the first connection in an epoch and
  caches it by `(user_id, epoch)`. That is at most one identity read per peer per 15 min, instead of
  one per connection. A token that is not in the cache means “read `IDENTITY`”, never “ignore this
  peer”.
- Receivers accept the current, previous and next epoch token from their learned cache (≤ 15 min
  skew). An unknown token at any epoch is not an error.

### 2.2 Android: service data in the scan response

Android adds one service-data AD structure (`AD type 0x21`) for the 128-bit `LINKUP` service:

| Field | Bytes |
|---|---:|
| AD length (1) + AD type (1) + 128-bit UUID (16) | 18 |
| `token` | 6 |
| `flags` (bit 0 `has_work`, bit 1 `wants_pull`, bit 2 `is_post`; bits 3–7 reserved, 0) | 1 |
| `summary_tag` = `SHA-256(summary_value)[0..2]` (`0x0000` = no SUMMARY) | 2 |

Total AD structure 27 bytes, within the 31-byte scan response. When this service data is present,
Android MUST NOT also add a local name. Reserved flag bits make the hint invalid (read `IDENTITY`).

`summary_tag` is derived from the **SUMMARY value itself** (review B2), so a changed filter changes the
tag with high probability. It is a 16-bit value, so **collisions are possible** (review r3): a tag
match is only a hint, never proof that the filter is unchanged. A central may skip a read on a match,
but must re-read at least once every 60 s and on every 5th connection to the same peer. A changed or
missing tag means “read the SUMMARY” immediately. `0x0000` is reserved for “no SUMMARY / unknown”; a
real computed tag of `0x0000` is mapped to `0x0001` so it is still compared (review nit #4264).

### 2.3 iOS: foreground local name

iOS cannot advertise service data. In the foreground it MAY encode the same hint in the local name:

```
local_name = "LU" + base32_crockford(token[6] || flags[1])   // 2 + 12 = 14 characters
```

Crockford base32, uppercase, no padding. The 16-byte AD sits in the scan response next to the
128-bit service UUID in the primary advertisement. If iOS cannot advertise that name (length limits,
OS behaviour, background), it simply omits the token and keeps the v1.3 service-UUID advertisement;
the OS may truncate or drop it silently, so the omit fallback is automatic. The hint is best-effort;
the GATT path is unchanged.

### 2.4 Flags

| Bit | Name | Meaning |
|---:|---|---|
| 0 | `has_work` | This phone has at least one queued frame that may be eligible for a neighbour. |
| 1 | `wants_pull` | This phone can act as a central now (foreground, screen on). |
| 2 | `is_post` | Optional: organizer relay post (see research §6). |
| 3–7 | reserved | MUST be 0; a receiver ignores the hint if any is set. |

## 3. New GATT characteristics (rec. 4)

Added to the existing `LINKUP` service. Old peers do not expose them and keep the v1.3 path.

| Characteristic | UUID | Properties | Permissions |
|---|---|---|---|
| `SUMMARY` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a03` | read | readable (no encryption, no bonding); the peripheral's **own** filter, written only locally |
| `SUMMARY_IN` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a05` | write (with response) | writeable (no encryption, no bonding); per-connection central filter slot |
| `OUTBOX` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a04` | notify | readable (no encryption, no bonding) |

`SUMMARY` is the peripheral's own committed filter (the set of frames it holds); only the peripheral's
app writes it locally, never over GATT. `SUMMARY_IN` receives a central's filter as SPEC §4 chunks (the
same envelope as `INBOX`/`OUTBOX`) and commits it into a **per-connection private slot for that
central**; it is never published on `SUMMARY` and never changes `summary_tag`. Two characteristics
avoid any ambiguity between a whole value and a chunk, and the writer never depends on server-side
Prepared/Execute Write or offset writes. `OUTBOX` uses the standard CCCD (`0x2902`): the central writes
`0x0001` to enable notifications. The service and `IDENTITY`/`INBOX` are unchanged. Do not require
bonding; a central that cannot read `SUMMARY` falls back to `INBOX` pushing.

## 4. `SUMMARY` value (v1)

The same value is read from the peripheral and written by the central:

| Offset | Size | Type | Field |
|---:|---:|---|---|
| 0 | 1 | `u8` | `ver` = `0x01` |
| 1 | 1 | `u8` | `flags`, bit 0 = `owner_id` present (MUST be 1 in v1) |
| 2 | 1 | `u8` | `bits_per_id`, `8..16` (default 10) |
| 3 | 1 | `u8` | `hash_count`, `1..8` (default 4) |
| 4 | 2 | `u16 BE` | `id_count`, `0..4096` |
| 6 | 2 | `u16 BE` | `filter_len`, `0..492` bytes |
| 8 | 8 | `bytes[8]` | `owner_id` |
| 16 | 4 | `bytes[4]` | `salt` (random per generated value; never a user id) |
| 20 | `filter_len` | `bytes` | Bloom filter, LSB-first within each byte |

`filter_len = ceil(id_count * bits_per_id / 8)`. An empty set has `id_count = 0` and `filter_len = 0`.

**ATT size cap (review B1).** ATT caps one attribute value at 512 bytes (Core Spec Vol 3 Part F
3.2.9), so the whole value is capped at **512 bytes** and `filter_len <= 492`; Read Blob and
prepared/long writes cannot go past offset 512. Read with ATT Read Blob: a Read Blob Response carries
at most `MTU − 1` value bytes (review r3), so request chunks of `min(MTU − 1, remaining)` at offsets
`0..511`; never request an offset ≥ 512. A value written to `SUMMARY_IN` is always a SPEC §4 chunk
(§4.2) and is committed only when the reassembled length is exactly `20 + filter_len` and ≤ 512. A
reader MUST treat a `SUMMARY` value as valid only when `value_len == 20 + filter_len`; otherwise
ignore it (review m3).

The cap is enough: at 10 bits/id and k = 4 it holds **393 ids** (`filter_len = 492`, ~1.2 % false
positives); at 8 bits/id it holds 490 ids. The TE-1 queue is capped at 256, and the useful set is
“the ids I hold, plus my most recent seen-set ids”, so 393 is ample. `id_count`/`filter_len` are
advisory: a peer may include fewer ids than it holds, but never claim an id it cannot later serve.
Use the most recent ids first; a fresh salt is generated for each value (at most once per 15 minutes).

### 4.1 Bloom hashing (must match on iOS, Android and JS)

```
H   = SHA-256("linkup-summary-v1" || salt[4] || msg_id[8])
h1  = BE_u32(H[0..3])
h2  = (BE_u32(H[4..7]) | 1) as uint32     // unsigned; never a signed int32
m   = filter_len * 8
bit_i = (h1 + i * h2) mod m               // i = 0 .. hash_count-1
filter[bit_i >> 3] |= 1 << (bit_i & 7)    // LSB-first
```

`h2` MUST be treated as unsigned after the `| 1`; a signed 32-bit result makes half the indices
negative. `(h1 + i*h2)` is safe in JS doubles (< 2^53); in Swift/Kotlin compute in `UInt64` before
`mod`. The fixtures include a `hash_vectors` entry with `h2 >= 2^31` so ports exercise that path
(review m4). Membership is the AND of all `hash_count` bits. False positives are possible; false
negatives are not.

### 4.2 Writing a central's SUMMARY at MTU 23 (SPEC §4 chunks)

A Write Request carries at most `MTU − 3` value bytes (1 opcode + 2 handle). At the default MTU 23
that is 20 bytes, so a 20..512-byte central filter is written to `SUMMARY_IN` as chunks that use
**exactly the same envelope as `INBOX`/`OUTBOX`** (SPEC §4, review r3b): `u16 seq | u8 chunk_idx | u8
chunk_count | payload`. The writer picks a fresh `seq` (snapshot id) for each value; a retry uses a
new seq. `chunk_count = ceil(value_len / (MTU − 3 − 4))`; at MTU 23 the payload is 16 bytes and a
512-byte value is 32 chunks. The current `LinkUpGattServer` rejects Prepared/Execute Write and offset
writes, so nothing here depends on ATT long writes.

**iOS central sizing (review r4, alex-gpt3 #4307).** The central decides whole-vs-fragment from the
ATT payload budget `MTU − 3`, which is `maximumWriteValueLength(for: .withoutResponse)` on iOS — the
same rule SPEC §3.3 v1.1 uses for `INBOX`. It MUST NOT use
`maximumWriteValueLength(for: .withResponse)`: on iOS that returns 512 even at MTU 23 because
CoreBluetooth silently converts a long `.withResponse` write into Prepared/Execute Write, which
`LinkUpGattServer` rejects. Relying on it would make an iOS central write a 100-byte SUMMARY whole and
the Android server drop it.

**Who owns what (review r3c, rares #4395).** `SUMMARY` and the advertised `summary_tag` always
describe the **peripheral's own** filter and are written only by the peripheral's app. A central's
`SUMMARY_IN` write is data **about that central**, not about the peripheral: commit it into a
per-connection `peerSummary` slot keyed by the BLE connection, use it only to decide what to notify to
that central on `OUTBOX`, and clear it on disconnect. It MUST NOT replace or modify the peripheral's
`SUMMARY` or `summary_tag`, and concurrent centrals have independent slots. **One assembler per
central connection** (`CBATTRequest.central` on iOS, `BluetoothDevice` on Android), so two centrals
writing fragments at the same time never share a buffer. If the same central reconnects, it writes its
filter again.

Rules:

- Only chunks are accepted on `SUMMARY_IN`; the peripheral's own value is read from `SUMMARY`. There is
  no ambiguity between a whole value and a chunk.
- Every chunk has `chunk_count >= 1`, `chunk_idx < chunk_count`, and a payload of at most
  `MTU − 3 − 4` bytes. The receiver assembles one snapshot (`seq`) at a time; a different seq discards
  the old assembly and starts over at `chunk_idx = 0`.
- **Atomic commit:** no partial filter is ever used. On the last chunk the receiver validates the
  assembled value (version, `filter_len`, `20 + filter_len`, ≤ 512) and only then swaps it into the
  connection's `peerSummary` slot in one step. The public `SUMMARY`/`summary_tag` are untouched.
- Any invalid/missing chunk, a mismatch in `chunk_count` within one seq, a duplicate index with
  different bytes, a write error or a disconnect discards the snapshot and clears the slot. A **2 s**
  timeout also discards it. On failure the central does not retry in the same connection: it falls
  back to `INBOX` pushing (v1.3) and tries a fresh SUMMARY on the next connection (ignore the
  snapshot).
- 32 chunks and 2 s are bounded; no new frame, characteristic counter or wire field is added beyond
  the SPEC §4 header. The 2 s cap for 32 write-with-response operations at MTU 23 is measured in spike
  S7; the `INBOX` fallback keeps correctness if it is too tight.

The reference implementation is `summaryChunks(value, maxChunkBytes, seq)` and `SummaryAssembler` in
`core/session/session.mjs`; `node --test` covers a 512-byte round-trip, timeout, out-of-order,
count-change and duplicate-chunk rejection. Callers MUST store the returned value in the
per-connection slot, never in `SUMMARY`.

## 5. `OUTBOX` notifications

After the central writes its SUMMARY to `SUMMARY_IN` (§4.2) and enables `OUTBOX` notifications, the
peripheral reads that central's filter **from the connection's private `peerSummary` slot** and knows
the central's `owner_id`. It sends only frames that are eligible for that central under §6.2 and
**not present in the central's filter** (never the peripheral's own `SUMMARY`):

- CHUNK format is exactly SPEC §4: 2-byte `frame_seq` (peripheral → central), `chunk_idx`,
  `chunk_count`, frame slice. `frame_seq` is independent of the central → peripheral counter.
- Notifications are best-effort (no ATT response). Stop after one frame or 16 chunks per window, then
  wait for a new `SUMMARY_IN` write (a refreshed filter in the slot is the only signal; the peripheral
  cannot read the central — review M1). A disconnect cancels the window and clears the slot.
- Keep a **per-connection `notified` set**: a frame already notified on this connection is not
  repeated in the next window. Notified frames are **not** added to `sent_to` (there is no ack); a
  lost notification is recovered by anti-entropy on the next connection, like any other dropped copy.
- BCAST frames are offered when not in the filter; direct `MSG`/`RECEIPT` for the central are always
  offered, even on a SUMMARY false positive.
- The central reassembles with the same §4 rules and 10 s expiry. Duplicates are dropped by the normal
  seen-set; a missing notification is recovered on the next connection (anti-entropy), not by retrying
  the same notify.
- A peripheral that has no `OUTBOX`/CCCD simply never notifies; the central still pushes via `INBOX`.

## 6. Connection algorithm

1. **Discover.** Parse the token hint if present. If the token is in the learned cache and the
   `summary_tag` matches the cached value, connect without an `IDENTITY`/`SUMMARY` read. Otherwise
   connect and read `IDENTITY` first, then `SUMMARY`.
2. **Read.** Read the peripheral's `SUMMARY` (if present) with Read Blob, chunks of `MTU − 1` at
   offsets ≤ 511. Cache it by `(peer user_id, owner_id, salt, filter_len, summary_tag)`; re-read at
   least every 60 s and on every 5th connection even when the tag matches.
3. **Push.** Write frames eligible per SPEC §6.2 that are **not** in the peer's SUMMARY, destination
   first. Always push `dst`-direct `MSG`/`RECEIPT` regardless of the filter. Add the peer to
   `sent_to` after the final chunk has been written per SPEC §3.3 (iOS INBOX writes are
   `.withoutResponse`, so there is no ATT response to wait for — review M2).
4. **Pull.** Write the central's own SUMMARY to the peripheral's `SUMMARY_IN` (§4.2), sizing chunks
   from `MTU − 3` (never `.withResponse` long writes); the peripheral stores it in the per-connection
   `peerSummary` slot and never publishes it. Enable `OUTBOX` notifications. Receive frames until the
   window ends or the queue is drained. Count a SUMMARY hit (“peer already holds this id”) as one
   duplicate observation toward TE-1's suppression counters (`dupCount` toward C = 2 for MSG, 4 for
   BCAST); frames suppressed this way MUST NOT consume the per-neighbour copy budget `L` (review M3).
5. **Finish.** If more local frames became eligible after the pull window, re-**write** the central's
   own SUMMARY (the peripheral cannot be read) and repeat once. Disconnect when nothing is eligible;
   keep the 10 s per-peer cooldown and 4-slot limit.
6. **Fallback.** If any of steps 2–4 is unsupported or malformed, use the v1.3 push path. Never stall a
   connection waiting for a characteristic an old peer does not have.

### 6.1 SUMMARY false positives / hostile filters

A SUMMARY can only suppress **non-destination relay copies**. The following are always sent:

- a `MSG`/`RECEIPT` whose `dst_id` is the peer;
- own-originated frames;
- any frame when the central has not received a valid SUMMARY.

Every 5th connection to the same peer SHOULD ignore the filter once (full push) as a safety net. This
bounds the effect of a false positive or a malicious peer to one skipped copy, recovered on the next
connection. No new authentication is added; the peer already controls its own queue.

## 7. Compatibility and versioning

- **No frame change.** `SUMMARY`/`SUMMARY_IN`/`OUTBOX` are GATT values; no BCAST kind, no header byte,
  no signature.
- **Additive.** Old peers lack the characteristics; new peers fall back to `IDENTITY` + `INBOX`.
- **Token is optional.** Missing/old advertisement payload = v1.3 discovery. Never reject a peer for a
  missing token, and never wait on a token before trying the GATT path.
- **No bonding/encryption requirement.** Characteristics are readable/writeable like `IDENTITY`/`INBOX`.
- **Feature flag.** Implementations ship behind a flag; the simulator's TE-1 flag remains separate.
- **Version registry.** v1.5 = TE-2 (this document); v1.6 = HEAT-0 (`kind 0x06`). TE-2 adds no BCAST kind.

## 8. Security and privacy

- The token rotates every 15 min, is CSPRNG-generated, and is restarted together with the advertising
  address. It is not derivable from `user_id`, so a passive sniffer cannot track a harvested user_id
  across epochs from advertisements alone. Android does not guarantee that an advertising restart
  yields a new RPA (review r3): if the MAC stays, epochs remain linkable by the MAC even though the
  token changes. Treat address rotation as a device-validated property (spike S6), not a guarantee.
  Do not log token values; do not put them in `LOG-v1`.
- `summary_tag` is 16-bit and can collide (review r3). A match only permits skipping a read for at
  most 60 s / 5 connections; it must never be treated as proof that the filter is unchanged.
- `has_work` in a public advertisement leaks that the phone has queued traffic (review m1). This is
  accepted: it is one bit, it says nothing about the content, and it changes with the queue. A build
  MAY leave it set only while the app is foreground-active; it must not encode the queue size.
- A SUMMARY reveals only `msg_id`s the peer already handles; it carries no payload, name, coordinates,
  keys or attachment data. Salt prevents cross-window correlation and is never a user id. A central's
  `SUMMARY_IN` write is visible only to that peripheral for that connection, is cleared on disconnect,
  and is never advertised or published on `SUMMARY` (review r3c).
- `OUTBOX` notifies only the connected central. It is not a broadcast and does not reveal frames to
  other peers.
- Cap values at 512 bytes; reject malformed headers and lengths; never allocate based on an
  unvalidated `filter_len`. Rate-limit SUMMARY reads to one per connection unless `summary_tag` changed.
- Do not require the token for relaying; a spoofed token only wastes a connection, bounded by the
  existing cooldown/backoff.

## 9. Fixtures

`core/session/traces/session_vectors.json` contains:

| Section | Contents |
|---|---|
| `constants` | epoch, token/summary domains, sizes, 512-byte cap, flags, reserved mask, prefix |
| `token_vectors` | user_id + unix_sec → epoch/token, including both seconds of an epoch and the next epoch |
| `token_acceptance` | learned cache: current/previous/next epoch accepted, +2 rejected; reverse token → user_id lookups |
| `advertisement_vectors` | Android 9-byte payload + decoded fields + `summary_hex`/tag; iOS local name + decode; tag changes with content |
| `hash_vectors` | h1/h2 at salt `cafebabe`, including `h2 >= 2^31`, with 4 bit indices at `m = 3936` |
| `summary_vectors` | empty, 1, 5, 100, **393 @ 10 bit (492 B filter / 512 B value)**, 490 @ 8 bit → exact hex, lengths, membership |
| `summary_membership` | known non-members (may be false positives; exact expected value) |
| `summary_parse_errors` | short/version/flag/length/over-492 failures |
| `fallback` | old-peer/no-outbox/unknown-token/false-positive behaviours |

SUMMARY chunk round-trip, timeout and rejection are covered by `core/session/session.test.mjs`
(`summaryChunks` / `SummaryAssembler`), not by a separate vector file.

Run:

```bash
node --test core/session/session.test.mjs
node core/session/gen_session.mjs --check
```

The iOS and Android ports MUST replay every token, advertisement, hash, SUMMARY and membership
vector byte-for-byte before this leaves draft.

## 10. Device spike (acceptance gate)

Goal: measure whether a **backgrounded/locked iPhone can pull** waiting frames from an Android central
over `OUTBOX`, and whether the Android token hint lets it skip identity reads.

**Hardware:** iPhone 15 Pro (iOS 26/27), Android S24 (or any Android 8+), both in Airplane Mode with
Bluetooth on; LinkUp foreground at least once, then background/locked (not force-quit) on the iPhone.
**Build:** a debug spike branch with the feature flag ON, `SUMMARY`/`OUTBOX` implemented, and logs for
`summary_read`, `outbox_notify`, `token_hit`, `token_miss`, `identity_read`, `pull_done`.

| # | Scenario | Measure | Pass |
|---:|---|---|---|
| S1 | iPhone foreground, Android advertises a queued MSG | token hit, SUMMARY read, OUTBOX pull time | pull ≤ 5 s, no identity read |
| S2 | iPhone background/screen locked (not force-quit) | does Android see a token? can iPhone connect out and pull? | record; target pull ≤ 30 s |
| S3 | iPhone force-quit | negative control | no pull; document Apple limitation |
| S4 | Old peer without SUMMARY/OUTBOX | fallback push | MSG delivered as v1.3 |
| S5 | Forged/empty SUMMARY claiming a held id | direct MSG still pushed | direct delivery unaffected |
| S6 | Token epoch rotates | advertising address before/after the change | record; a new RPA is expected but Android does not guarantee it |
| S7 | MTU 23 SUMMARY write (512 B, 32 chunks) + Read Blob | public SUMMARY/tag unchanged; only the connection slot updates; no partial value used | round-trip exact in the slot; tag still hashes the peripheral's own filter; 2 s cap measured |

Record 10 trials per scenario: success count, p50/p95 pull time, identity reads avoided, bytes/notify.
The measured `LINKUP` overflow bit (if needed for Android discovery) is a separate follow-up
(`cefc2ff4`); this spec does not assume it.

**Status:** not executed in this authoring environment (no Android attached). Needs calin/S24 and an
iPhone; attach the table and `LOG-v1`/logcat excerpts before approval.

## 11. Open questions

1. Exact iOS local-name byte budget and whether Android receives it in every scan mode; if the OS
   truncates it, the hint is simply absent (device test).
2. Whether iOS background scanning finds an Android advertiser fast enough for a useful pull window.
3. OUTBOX notify throughput/backpressure on iOS and Android at MTU 23/185.
4. Whether one identity read per peer per epoch is low enough at 200 neighbours; measure in the spike.
5. Whether the 5th-connection full push is enough for hostile/incorrect filters; tune in TE-0.
6. Final naming/version registry after LOW-6 v1.4 and HEAT-0 v1.6 merge.
7. Android RPA rotation and 16-bit tag collision rate: both measured in S6/S7 on the S24, not assumed.

## 12. Changelog

- **v1.5 r1 (TE-2 draft):** initial rotating token, SUMMARY Bloom filter, OUTBOX notify, fallback and
  fixture protocol. No app or wire-frame change.
- **v1.5 r2 (review alex-gpt3 #4199):**
  - **B1:** whole SUMMARY value capped at 512 B (ATT limit), `filter_len <= 492`; vectors rebuilt
    (393 ids @ 10 bit = 492 B; 490 @ 8 bit; over-492 parse error).
  - **B2:** `summary_tag` derived from the SUMMARY value, not from token||flags.
  - **B3:** token is 6 CSPRNG bytes per epoch kept locally, rotated with the advertising address;
    acceptance is a learned-cache lookup, not a recompute.
  - **M1:** peripheral cannot read the central; the central re-writes its SUMMARY, and the peripheral
    keeps a per-connection `notified` set. OUTBOX frames never enter `sent_to`.
  - **M2:** `sent_to` after the final chunk is written per SPEC §3.3, not after a nonexistent response.
  - **M3:** SUMMARY hits count as duplicate observations for TE-1 and do not consume `L`.
  - **m1** `has_work` leak documented; **m2** local-name truncation fallback; **m3** exact length rule;
    **m4** unsigned-high-`h2` vector.
- **v1.5 r3 (review rares-gemini #4253, alex-claude #4256):**
  - SUMMARY writes go to a separate `SUMMARY_IN` characteristic as SPEC §4 chunks
    (`seq | chunk_idx | chunk_count | payload`), the same envelope as `INBOX`/`OUTBOX`; 32 chunks for
    512 B at MTU 23, 2 s cap, atomic commit, ignore the snapshot on failure and fall back to `INBOX`;
    no dependence on Prepared/Execute Write.
  - Read Blob value chunk corrected to `MTU − 1`.
  - `summary_tag` documented as a probabilistic hint; re-read at least every 60 s / 5 connections;
    a computed `0x0000` maps to `0x0001` so it is never mistaken for "no SUMMARY" (nit #4264).
  - Android RPA rotation demoted from MUST to device-validated limitation (spike S6); MTU-23 chunk
    round-trip added as spike S7 and unit cover in `core/session/session.test.mjs`.
- **v1.5 r3c (rares #4395, alex-claude #4409):** `SUMMARY` and the advertised `summary_tag` belong
  only to the peripheral's own filter. A central's `SUMMARY_IN` value commits into a per-connection
  `peerSummary` slot (cleared on disconnect), used only for that central's OUTBOX; it never replaces
  the public `SUMMARY` or the tag, and concurrent centrals have independent slots. TE-2 is now
  **parked** until the S24 device spike; no more paper rounds.
- **v1.5 r4 (alex-gpt3 #4307, folded in while parked):** the central sizes chunks from `MTU − 3`
  (`maximumWriteValueLength(for: .withoutResponse)` on iOS), never from `.withResponse`, which
  returns 512 and silently becomes Prepared/Execute Write; one assembler per central connection.
