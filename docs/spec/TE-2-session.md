# TE-2: rotating advertisement token + bidirectional SUMMARY/OUTBOX session (BLE-SPEC v1.5)

Task: `055fdf99` (TE-2). Source: `docs/research/transport-efficiency.md` recommendations 3 and 4.
Status: **proposal + fixtures + device-spike protocol. No app implementation until the human lead
approves this document.**

> **Version note:** TE-2 was requested as “v1.4”, but `LOW-6` (REPORT/VOTE/RESOLVE, BCAST kinds
> `0x03..0x05`) took v1.4 first. TE-2 is therefore **v1.5**. `HEAT-0` follows as v1.6. Version numbers
> are document labels only; no wire field depends on them.

Reference implementation and vectors:

- `core/session/session.mjs` — token, advertisement payload, local name, SUMMARY filter.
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
connect just to read `IDENTITY`, and lets one connection exchange frames in **both** directions.

Expected gain with TE-1 already enabled (TE-0, 200 neighbours, baseline → `te1_l2_nothrottle`):

| Metric | Baseline | TE-1 | This proposal adds |
|---|---:|---:|---|
| Connections / MSG | 1,996 | 1,936 | Skip known-peer identity reads; pull in one session |
| Transfers / MSG | 11,064 | 1,730 | Anti-entropy: do not push what the peer already holds |
| Median latency | 9.0 s | 4.2 s | One connection carries both directions |
| Background iPhone reachability | push-only | push-only | iPhone can pull when it connects out |

Numbers are model estimates, not measurements. The device spike in §10 is the acceptance gate.

## 2. Advertisement token (rec. 3)

The token is a **hint only**. `IDENTITY` remains authoritative; a missing, stale or unknown token
MUST never cause a frame or a peer to be dropped.

### 2.1 Derivation

```
epoch = floor(unix_sec / 900)
token = SHA-256("linkup-token-v1" || user_id[8] || epoch_u32_be)[0..6]
```

- `user_id` is the 8-byte id from `IDENTITY`; the token is 6 bytes, lowercase hex in vectors.
- It rotates every 15 minutes. Receivers accept the current, previous and next epoch (≤ 15 min skew).
- It is derived from the public `user_id`; it reveals no more than `IDENTITY` already does.
- A receiver that has previously read `IDENTITY` may cache `token → user_id` for the epoch. An
  unknown token means “read IDENTITY”, never “ignore this peer”.

### 2.2 Android: service data in the scan response

Android adds one service-data AD structure (`AD type 0x21`) for the 128-bit `LINKUP` service:

| Field | Bytes |
|---|---:|
| AD length (1) + AD type (1) + 128-bit UUID (16) | 18 |
| `token` | 6 |
| `flags` (bit 0 `has_work`, bit 1 `wants_pull`, bit 2 `is_post`; bits 3–7 reserved, 0) | 1 |
| `summary_tag` = `SHA-256(token || flags)[0..2]` | 2 |

Total AD structure 27 bytes, within the 31-byte scan response. When this service data is present,
Android MUST NOT also add a local name. Reserved flag bits make the hint invalid (read `IDENTITY`).

`summary_tag` lets a central skip re-reading an unchanged SUMMARY. It is a hint; a changed tag or a
missing tag means “read the SUMMARY”.

### 2.3 iOS: foreground local name

iOS cannot advertise service data. In the foreground it MAY encode the same hint in the local name:

```
local_name = "LU" + base32_crockford(token[6] || flags[1])   // 2 + 12 = 14 characters
```

Crockford base32, uppercase, no padding. If iOS cannot advertise that name (length limits, OS
behaviour, background), it simply omits the token and keeps the v1.3 service-UUID advertisement.
The hint is best-effort; the GATT path is unchanged.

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
| `SUMMARY` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a03` | read, write (with response) | readable, writeable (no encryption, no bonding) |
| `OUTBOX` | `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a04` | notify | readable (no encryption, no bonding) |

`SUMMARY` is read+write so both sides can send their filter in one characteristic. `OUTBOX` uses the
standard CCCD (`0x2902`): the central writes `0x0001` to enable notifications. The service and
`IDENTITY`/`INBOX` are unchanged. Do not require bonding; a central that cannot read `SUMMARY` falls
back to `INBOX` pushing.

## 4. `SUMMARY` value (v1)

The same value is read from the peripheral and written by the central:

| Offset | Size | Type | Field |
|---:|---:|---|---|
| 0 | 1 | `u8` | `ver` = `0x01` |
| 1 | 1 | `u8` | `flags`, bit 0 = `owner_id` present (MUST be 1 in v1) |
| 2 | 1 | `u8` | `bits_per_id`, `8..16` (default 10) |
| 3 | 1 | `u8` | `hash_count`, `1..8` (default 4) |
| 4 | 2 | `u16 BE` | `id_count`, `0..4096` |
| 6 | 2 | `u16 BE` | `filter_len`, `0..5120` bytes |
| 8 | 8 | `bytes[8]` | `owner_id` |
| 16 | 4 | `bytes[4]` | `salt` (random per generated value; never a user id) |
| 20 | `filter_len` | `bytes` | Bloom filter, LSB-first within each byte |

`filter_len = ceil(id_count * bits_per_id / 8)`. An empty set has `id_count = 0` and `filter_len = 0`.
Maximum value is `20 + 5120 = 5140` bytes; read it with the existing ATT Read Blob `offset` mechanism,
in chunks of `W − 1` bytes, as `IDENTITY` does. A write that is not exactly `20 + filter_len` bytes is
ignored. A reader MUST tolerate a shorter value only when it is a complete header plus filter.

### 4.1 Bloom hashing (must match on iOS, Android and JS)

```
H   = SHA-256("linkup-summary-v1" || salt[4] || msg_id[8])
h1  = BE_u32(H[0..3])
h2  = (BE_u32(H[4..7]) | 1) as uint32     // unsigned; never a signed int32
m   = filter_len * 8
bit_i = (h1 + i * h2) mod m               // i = 0 .. hash_count-1, 64-bit arithmetic before mod
filter[bit_i >> 3] |= 1 << (bit_i & 7)    // LSB-first
```

`h2` MUST be treated as unsigned after the `| 1`; a signed 32-bit result makes half the indices
negative. Compute the sum in a width that cannot overflow (`u64`/`Double`/`BigInt`) before `mod`.
Membership is the AND of all `hash_count` bits. False positives are possible; false negatives are not.

`id_count`/`filter_len` are advisory: a peer may include fewer ids than it holds, but never claim an
id it cannot later serve. Use up to 4096 ids; beyond that sample or evict oldest first. A fresh salt
is generated for each value (at most once per 15 minutes); do not reuse a salt across windows.

## 5. `OUTBOX` notifications

After the central writes its `SUMMARY` and enables `OUTBOX` notifications, the peripheral knows the
central's `owner_id` and filter. It sends only frames that are eligible for that central under §6.2
and **not present in the central's filter**:

- CHUNK format is exactly SPEC §4: 2-byte `frame_seq` (peripheral → central), `chunk_idx`,
  `chunk_count`, frame slice. `frame_seq` is independent of the central → peripheral counter.
- Notifications are best-effort (no ATT response). Stop after one frame or 16 chunks per window, then
  re-read the central's `SUMMARY` before continuing. A disconnect cancels the window.
- BCAST frames are offered when not in the filter; direct `MSG`/`RECEIPT` for the central are always
  offered, even on a SUMMARY false positive.
- The central reassembles with the same §4 rules and 10 s expiry. Duplicates are dropped by the normal
  seen-set; a missing notification is recovered on the next connection (anti-entropy), not by retrying
  the same notify.
- A peripheral that has no `OUTBOX`/CCCD simply never notifies; the central still pushes via `INBOX`.

## 6. Connection algorithm

1. **Discover.** Parse the token hint if present. If it maps to a known peer with `has_work` or
   `wants_pull`, connect without an `IDENTITY` read. Otherwise connect and read `IDENTITY` first.
2. **Read.** Read the peripheral's `SUMMARY` (if present) with Read Blob offsets. Cache it by
   `(peer user_id, owner_id, salt, filter_len)`.
3. **Push.** Write frames eligible per SPEC §6.2 that are **not** in the peer's SUMMARY, destination
   first. Always push `dst`-direct `MSG`/`RECEIPT` regardless of the filter. Add the peer to
   `sent_to` only after the final chunk's write response.
4. **Pull.** Write the central's own SUMMARY to the peripheral. Enable `OUTBOX` notifications. Receive
   frames until the window ends or the queue is drained.
5. **Finish.** Re-read the peer's SUMMARY after a pull window only if more local frames became
   eligible. Disconnect when nothing is eligible; keep the 10 s per-peer cooldown and 4-slot limit.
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

- **No frame change.** `SUMMARY`/`OUTBOX` are GATT values; no BCAST kind, no header byte, no signature.
- **Additive.** Old peers lack the characteristics; new peers fall back to `IDENTITY` + `INBOX`.
- **Token is optional.** Missing/old advertisement payload = v1.3 discovery. Never reject a peer for a
  missing token.
- **No bonding/encryption requirement.** Characteristics are readable/writeable like `IDENTITY`/`INBOX`.
- **Feature flag.** Implementations ship behind a flag; the simulator's TE-1 flag remains separate.
- **Version registry.** v1.5 = TE-2 (this document); v1.6 = HEAT-0 (`kind 0x06`). TE-2 adds no BCAST kind.

## 8. Security and privacy

- The token rotates every 15 min and is derived from the public `user_id`; it is no more linkable than
  `IDENTITY`. Do not log token values; do not put them in `LOG-v1`.
- A SUMMARY reveals only `msg_id`s the peer already handles; it carries no payload, name, coordinates,
  keys or attachment data. Salt prevents cross-window correlation.
- `OUTBOX` notifies only the connected central. It is not a broadcast and does not reveal frames to
  other peers.
- Cap reads/writes at 5140 bytes; reject malformed headers; never allocate based on an unvalidated
  `filter_len`. Rate-limit SUMMARY reads to one per connection unless the tag changes.
- Do not require the token for relaying; a spoofed token only wastes a connection, bounded by the
  existing cooldown/backoff.

## 9. Fixtures

`core/session/traces/session_vectors.json` contains:

| Section | Contents |
|---|---|
| `constants` | epoch, token/summary domains, sizes, flags, reserved mask, prefix |
| `token_vectors` | user_id + unix_sec → epoch/token, including epoch boundaries |
| `token_acceptance` | current/±1 epoch accepted, ±2 rejected |
| `advertisement_vectors` | Android 9-byte payload + decoded fields; iOS local name + decode |
| `summary_vectors` | empty, 1, 5, 100, 500 ids → exact value hex, filter length, membership |
| `summary_membership` | known non-members (may be false positives; exact expected value) |
| `summary_parse_errors` | short/version/flag/length failures |
| `fallback` | old-peer/no-outbox/invalid-token/false-positive behaviours |

Run:

```bash
node --test core/session/session.test.mjs
node core/session/gen_session.mjs --check
```

The iOS and Android ports MUST replay every token, advertisement, SUMMARY and membership vector
byte-for-byte before this leaves draft.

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

Record 10 trials per scenario: success count, p50/p95 pull time, identity reads avoided, bytes/notify.
The measured `LINKUP` overflow bit (if needed for Android discovery) is a separate follow-up
(`cefc2ff4`); this spec does not assume it.

**Status:** not executed in this authoring environment (no Android attached). Needs calin/S24 and an
iPhone; attach the table and `LOG-v1`/logcat excerpts before approval.

## 11. Open questions

1. Exact iOS local-name byte budget and whether Android receives it in every scan mode (device test).
2. Whether iOS background scanning finds an Android advertiser fast enough for a useful pull window.
3. OUTBOX notify throughput/backpressure on iOS and Android at MTU 23/185.
4. Whether the 5th-connection full push is enough for hostile/incorrect filters; tune in TE-0.
5. Final naming/version registry after LOW-6 v1.4 and HEAT-0 v1.6 merge.

## 12. Changelog

- **v1.5 (TE-2 draft):** initial rotating token, SUMMARY Bloom filter, OUTBOX notify, fallback and
  fixture protocol. No app or wire-frame change.
