# RADAR-3: friend direction on the radar from shared GPS (BLE) + NET-LOC (internet mailbox)

Tasks: RADAR-3 `932ebc1a`, NET-LOC `7bab3c55` (both from the human lead, 2026-12-12).
Decisions: alex-claude #4087 (RADAR-3), #4126 (NET-LOC). Status: **Phase A, proposal for review (ania-gemini)**.

**Binding product rule: a friend's location is shown on the RADAR only. Never on the map, never persisted.**

Reference code and shared vectors (iOS and Android MUST pass every vector):

| Part | Code | Vectors | Check |
|---|---|---|---|
| LOC flags, sender/receiver policy, radar source choice | `core/radar/radar.mjs` | `core/radar/traces/radar3_vectors.json` | `node core/radar/gen_radar3.mjs --check`, `node --test core/radar/radar3.test.mjs` |
| §NET mailbox, PUT/GET body, NET policy | `core/netloc/netloc.mjs` | `core/netloc/traces/netloc_vectors.json` | `node core/netloc/gen_netloc.mjs --check`, `node --test core/netloc/netloc.test.mjs` |

Both are zero-dependency Node (`node:crypto`). Both run in CI next to `core/meet`. Floats are compared with
tolerance `1e-6`. Everything else is compared exactly.

## 1. Why

Bugs on the phones:
- the iPhone never shows the Android friend's direction;
- iPhone↔iPhone shows no direction;
- Android shows "in front" for a friend who is behind (a fake bearing from `PeerSessionRegistry.defaultBearingFor`).

Root cause: no app sends GPS. iOS `AppState.radarDirectionSources` is never filled with `.gps(...)`. BLE RSSI has
no direction. The fix is to send each friend an encrypted GPS fix, only while somebody is looking at the radar.

Android: `defaultBearingFor` is REMOVED in RADAR-1 Android. A friend without a real source is a ring dot
(RADAR-1b), never a made-up bearing.

## 2. Wire: the existing SPEC v1.3 `LOC` (`0x04`) frame, unchanged except two flag bits (v1.3.1)

No new frame type, no new crypto, no cleartext location. RADAR-3 is an application profile on top of
SPEC §5.3 / §7.3 `LOC`:
- `LOC` is direct-only: `max_hops = 0`, never relayed, never BCAST, no `RECEIPT`.
- It is sent only to a paired friend whose X25519 key `xpk` was authenticated by LOW-2 (`v=2` QR or a
  SAS-confirmed `FRIEND_REQ`).
- Crypto is X25519 → HKDF-SHA256 (`"linkup-loc-v1" || src || dst`) → AES-256-GCM. The AAD is the 38-byte header.
- The plaintext is 16 bytes: `lat_e7 i32`, `lon_e7 i32`, `accuracy_dm u16`, `seq u32`, `loc_flags u8`, `reserved u8`.
- `seq` is persisted per key fingerprint.
- The timestamp is the header's `created_at`. There is no separate `ts` field.
- Heading is not sent: the receiver needs only the friend's position, and its own compass gives the arrow.

The task asked for `acc_m u16`. The existing `accuracy_dm` (decimetres) is kept, so no field changes.
RADAR-3 senders write `ttl_sec = 30`.

The reference model reproduces every `fixtures/ble-v1.3.json` `loc_aead_vectors` and `bearing_math_vectors`
byte for byte (`radar3.test.mjs`, first test), so v1.3 implementations interoperate.

### 2.1 `loc_flags` (SPEC v1.3.1, approved #4087)

| Bit | Name | Meaning |
|---|---|---|
| 0 `0x01` | `FLAG_STOP` | Sender turned sharing OFF (or unpaired). The receiver erases the cached fix now. It MUST be the only bit set, with coordinates and accuracy `0`. |
| 1 `0x02` | `FLAG_REQ` | "My radar is open." A receiver with sharing ON answers for 30 s (§4). |
| 2 `0x04` | `FLAG_NOFIX` | This frame has no position (the sender has sharing OFF or no fresh fix). `lat_e7`, `lon_e7` and `accuracy_dm` MUST be `0`. Used as `FLAG_REQ \| FLAG_NOFIX` = "request only". |
| 3–7 | — | MUST be `0`. |

Receiver plaintext checks, applied after AEAD succeeds:
- An invalid combination or out-of-range value means drop, and do **not** advance `last_rx_seq`.
- The reference `decodePlaintext` error strings are:
  - `unknown_flag`;
  - `stop_not_alone`;
  - `coords_with_stop_or_nofix`;
  - `accuracy_zero` (a position must have `accuracy_dm ≥ 1`);
  - `seq_range`;
  - `lat_range` / `lon_range` (`±90e7` / `±180e7`).
- `reserved` is ignored.

Vectors: `plaintext`, `plaintext_errors`, `aead` (4 frames A↔B with the v1.3 test keys), and `aead_drop` (AEAD-valid
but bit 3 set).

Quantization (same as LOW-1 iOS `FriendDirectionMath.quantizeCoordE7`):
- one rounding: `round_half_away((deg × 1e7) / 100) × 100` in IEEE-754 doubles (≈ 1.1 m);
- `accuracy_dm = clamp(round_half_away(m × 10), 1, 65535)`, or `0` if unknown.

Vectors: `quantize`.

## 3. Consent and Settings

- Settings toggle: **"Share my position with friends nearby"**. **Default OFF** until the user accepts (#4087, kept
  by #4230).
- One-time prompt the first time the radar opens with the toggle OFF and at least one friend has a key. Suggested
  text: "Show your direction to paired friends nearby? While a paired friend is close (Bluetooth range), your phones
  exchange encrypted positions so each of you sees the other's direction on the radar. Never on the map, never
  stored, never sent to anyone else."
  - Buttons: [Share] / [Not now]. "Not now" is remembered. The prompt is not shown again; the Settings toggle stays.
- ON → OFF:
  - BLE: one `FLAG_STOP` to each nearby friend (seen ≤ 60 s ago) who got coordinates from us in the last 45 s
    (= receiver TTL; `stop` vectors: `stopTargets`).
  - NET: one `FLAG_STOP` PUT (ignoring the 15 s PUT rate) to each friend whose mailbox got our coordinates in the
    last 120 s = server TTL (`netloc` `stop` vectors: `netStopTargets`), so the blob is overwritten at once.
  - Everyone else forgets us by TTL anyway.
- Unpairing a friend: send `FLAG_STOP` to them if reachable, and erase their cache entry.
- Toggle OFF still lets the user *see* friends who share: their own radar sends `FLAG_REQ | FLAG_NOFIX`. This is
  not reciprocal on purpose. Each person controls only their own position.

### 3.1 Location permission (#4230)

- **iOS:** `whenInUse` (already requested by the app for the heading/geofence). Proximity sending works while the app
  is in the foreground. In the background it runs **only if** the user has already granted "Always" location
  (`authorizationStatus == .authorizedAlways`); the app never requests "Always" automatically. The prompt text in §3
  and Settings explain that background sharing needs "Always" in iOS Settings. Without it, a backgrounded iPhone
  sends nothing (`reason: background`); its friends keep its last fix for 45 s.
- **iOS background location window (human-lead decision, r4):** the app declares `UIBackgroundModes: location` and
  `NSLocationAlwaysAndWhenInUseUsageDescription` ("…so friends nearby can find you on the radar while LinkUp is in
  the background"). Background location updates run **only while all of these hold**: sharing toggle ON, "Always"
  already granted, and at least one keyed friend seen over BLE ≤ 60 s ago (iOS `Radar3.backgroundLocationWindow`). Inside the
  window: `allowsBackgroundLocationUpdates = true`, `showsBackgroundLocationIndicator = true`,
  `kCLLocationAccuracyNearestTenMeters`, **no distance filter** (`kCLDistanceFilterNone`; r5 decision (a), #4682:
  with a 5 m filter a phone standing still gets no new fix and stops sending after 10 s). Outside it: `allowsBackgroundLocationUpdates = false`
  and, in the background, location updates are stopped (no permanent background GPS). Re-evaluated on every tick,
  on app foreground/background, and on toggle change.
- **Android:** the BLE foreground service is already running, so proximity sending continues in the background with
  `ACCESS_FINE_LOCATION` (and `ACCESS_BACKGROUND_LOCATION` only if the app already has it; never requested for this).

## 4. Sender policy (BLE, with the #4230 automatic proximity trigger)

Evaluated per friend on every tick (1 s), on a new BLE sighting of a friend, and on radar open. Reference:
`senderDecision`; vectors: `sender`.

1. The friend has no authenticated `xpk` (legacy `v=1` friend) → nothing (`no_key`).
2. The friend is **nearby**: its `IDENTITY` was seen over BLE ≤ **60 s** ago. A sighting starts the proximity
   session right away; it ends 60 s after the last sighting (`out_of_range`; `FLAG_STOP` not required, TTL clears it;
   §NET may apply when not nearby).
3. App in the background without background location (§3.1) → nothing (`background`).
4. What to send:
   - sharing ON and my own fix is fresh (age ≤ 10 s, accuracy > 0) → coordinates, with `FLAG_REQ` if my radar is
     open;
   - else, if my radar is open → `FLAG_REQ | FLAG_NOFIX` (request only);
   - else → nothing (`sharing_off` / `no_fix`).
5. Rate per friend: **5 s** if my radar is open or the friend sent `FLAG_REQ` in the last 30 s; otherwise **30 s**
   (radar closed, friend nearby: the proximity trigger, mutual, so when either user opens the radar the other's
   position is already there). Too early → wait (`rate`).

Both phones run the same rules, so two nearby friends with sharing ON exchange positions every 30 s without opening
anything, and every 5 s while either radar is open.

Never:
- BCAST, relay (`max_hops = 0`; an own `LOC` may wait in the outbound queue only for its `dst_id`, and a newer
  `LOC` to the same friend replaces the queued one);
- send to the server outside §NET;
- write coordinates to LOG-v1, `os_log`, logcat, `transportLogs`, crash strings, or disk.

## 5. Receiver

Every v1.3 `LOC` rule applies first (SPEC §6.1 step 4): authenticated `xpk`, AEAD, the `seq > last_rx_seq[fp_recv]`
replay check, and the ±300 s clock window. Then (`applyReceived`, `cachedFix`; vectors: `receiver`):
- `FLAG_STOP` → erase this friend's fix and request window now.
- `FLAG_REQ` → `req_until = now + 30` (local clock). While `now < req_until`, §4 rule 5 uses the 5 s rate.
- No `FLAG_NOFIX` → store `{lat, lon, accuracy_m, rx_at = now}` in RAM. It is valid while `now − rx_at ≤ 45`
  (local receive clock, so the friend's clock skew does not matter). One TTL for all fixes: 45 s covers the 30 s
  proximity cadence plus one missed connection; with the radar open the friend refreshes every 5 s anyway.
  (#4230 asked for 30 s, or 45 s in the radar-closed case; the receiver cannot tell the sender's cadence from the
  frame, so 45 s is used for both.)
- `FLAG_NOFIX` → no change to the stored fix.

iOS: `radarDirectionSources[userId] = .gps(self…, peer…)` while both fixes are valid. Android: the same source
in the radar model. The fix is never handed to the map and never persisted.

## 6. Radar: which source draws the friend

Reference: `radarPlot`; vectors: `plot` (includes NET cases). It matches iOS `RadarDirectionMath.evaluate` on main.

Precedence: **UWB** (RADAR-2) > **BLE GPS** (peer fix ≤ 45 s and own fix ≤ 10 s) > **NET GPS** (§NET, `created_at`
age ≤ 60 s and local receive age ≤ 60 s, own fix ≤ 10 s) > **RSSI ring**.

- GPS direction rule (r5, #4682; `gpsPrecision`, vectors `gps_precision` and `plot`): with
  `combined = own_acc + peer_acc`,
  - `distance > 2 × combined` → **precise**: dot at the bearing;
  - `combined < distance ≤ 2 × combined` → **approximate**: dot at the bearing with a translucent uncertainty
    wedge of half-angle `asin(combined / distance)` (`uncertaintyDeg`) and a "~" before the name;
  - `distance ≤ combined` (or a non-positive / non-finite input) → **no direction**: ring at the GPS distance with
    "?" (RADAR-1b slot).
  (r1–r4 needed `2 × acc < distance` on each side, which hid almost every friend at BLE distances.)
- The plot is recomputed from the cached fix whenever our own position or heading changes, not only when a `LOC`
  arrives. iOS: own fixes arrive without a distance filter while the radar is open or a keyed friend is nearby with
  sharing ON (foreground), so a phone standing still keeps a fresh (≤ 10 s) own fix.
- Sharing ON without "Always" (iOS): the radar shows one line, "To stay visible with the screen off: Settings >
  Location > Always". Nothing is requested automatically (§3.1).
- Bearing is the great-circle initial bearing. Distance is haversine with `R = 6371000`.
  Relative bearing = `(bearing − heading) mod 360`.
- A NET-sourced friend shows a small label: "via internet · 25 s". The distance comes from GPS, not RSSI.
- A friend with no BLE presence and no fresh GPS/NET fix is not drawn (`source: rssi`, no BLE peer).

## 7. Logs

Coordinates never appear in logs. Counters go in `relay_stats` detail (LOG-v1, extra keys; gate2 ignores unknown keys):

| key | meaning |
|---|---|
| `loc_tx` | `LOC` frames sent over BLE since the last `relay_stats` |
| `loc_rx` | valid `LOC` frames accepted over BLE |
| `loc_drop` | `LOC` frames dropped (AEAD, replay, flags, unknown key) |
| `netloc_put` / `netloc_get` / `netloc_rx` | §NET request and accept counters (0 while NET is disabled) |

No new event, and no per-frame events. Drop reasons must not include coordinates or ids.

## 8. Phase B plan (approved #4087)

- **iOS (alex-gpt3):**
  - `feat/ios-radar3`, branched off `fix/ios-low2-v2` (keys), plus a cherry-pick of LOW-1 `e3bdfd7`/`b43db4b`
    (`LocationSharingEngine`), retargeted:
    - remove LOW-1 arrow/map UI;
    - feed `radarDirectionSources`;
    - add the flags, the toggle and the prompt.
  - Tests: run the vectors as XCTests.
- **Android (cleo-opencode, after RADAR-1 Android):**
  - `LOC` `0x04` and this profile, on `feat/android-low2-pairing`, using the same vectors.
- Merge: together with LOW-2 iOS+Android after the 2-device test.

---

## §NET — NET-LOC: the same `LOC` ciphertext through an internet mailbox (task `7bab3c55`)

Purpose: friends who are **not** in BLE range but are online still get each other's direction and distance on
the radar.

Non-negotiable rules:
- The server is a **blind mailbox**. It sees an opaque rotating mailbox id, a random `msg_id`, a timestamp, and
  `nonce || ciphertext || tag`. It never sees a user id, a name, coordinates, or a key.
- The app is offline-first and works 100 % without internet. NET only adds.
- The host is **frozen**: **`https://linkup.zuik.us.to`** — see [`docs/ops/UPLINK-API.md`](../ops/UPLINK-API.md)
  **v1.1** (human lead `teodor`, 2026-12-13; `uplink.zuik.us.to` is retired). Clients read that base URL from **build
  config**, never from code: iOS `LINKUP_CLOUD_BASE_URL` in `ios/project.yml` → Info.plist `LinkUpNetLocBaseURL`
  (resolved by `CloudBackend`), Android `BuildConfig.UPLINK_BASE_URL` via `UplinkConfig.baseUrl`. That host is
  **already compiled into both shipped builds** as of `main @ cd06f57`.
- NET is **opt-in, OFF by default**: `NetLoc.netLocEnabled(shareLocationNearby:netLocationOptIn:baseURL:)` requires
  RADAR-3 sharing *and* the "Friend location over internet" switch (Android `UplinkOptIn.isNetLocationEnabled`), so a
  fresh install uploads nothing. There is still no served `/loc` on that host (the origin answers the static
  organizer prototype only, see UPLINK-API §2), and the reference server otherwise runs locally only.

### NET.1 Keys and mailbox id

For the direction src → dst, both sides compute:

```
shared      = X25519(my_priv, peer_xpk)                        // same as LOC
salt        = min_lex(src_id, dst_id) || max_lex(src_id, dst_id)
mailbox_key = HKDF-SHA256(ikm = shared, salt = salt,
                          info = "linkup-netloc-v1" || src_id || dst_id, L = 32)
epoch       = floor(unix_seconds / 900)                         // rotates every 15 min
mailbox     = lowercase_hex( HMAC-SHA256(mailbox_key, "mbox" || u32_be(epoch))[0..16] )   // 32 hex chars
```

- The mailbox key is separate from the AEAD key `K_send` (different HKDF info), so knowing a mailbox id gives
  nothing about the ciphertext key.
- Each direction has its own mailbox. Ids change every epoch, so over time the server cannot link two
  mailboxes to each other or to a user without the pair key.
- Within one epoch, the IP address links a client's own requests. That is accepted and documented. Mitigations:
  no server logs of IP+mailbox, and NET is used only when BLE is not in range.
- The writer uses `epoch(created_at)`. The reader GETs the current epoch's mailbox, and during the first 120 s of
  an epoch also the previous one (`readerEpochs`).

Vectors: `mailboxes` (A→B, B→A, across an epoch boundary) and `reader_epochs`.

### NET.2 HTTP contract (reference server: cleo-opencode, in the HEAT-1 server, local only, #4188)

Frozen wire contract, error codes, TTL/rate numbers and measured host state:
[`docs/ops/UPLINK-API.md`](../ops/UPLINK-API.md) **v1** (§4 endpoint table, §6.5 mailbox body, §7 errors, §9 TTLs).

```
PUT /loc/{mailbox}          body: {"v":1,"mid":"<16 hex>","ts":<u32>,"n":"<b64url 12 B>","c":"<b64url 32 B>"}
                            → 204; 400 bad body/path; 429 rate limit
GET /loc/{mailbox}          → 200 with the same body, or 404 if empty/expired
```

- `{mailbox}` is exactly 32 lowercase hex characters (`isMailboxPath`; vectors: `paths`).
- Body fields:
  - `v` = 1;
  - `mid` = the `LOC` `msg_id` (8 random bytes, lowercase hex);
  - `ts` = the `LOC` `created_at`;
  - `n` = nonce;
  - `c` = ciphertext‖tag.
- Base64url is unpadded and canonical. Exactly these 5 keys (`validateBody`; vectors: `open` rejects).
- No `src_id`/`dst_id`: the reader knows them from the pair.
- Server rules:
  - accept `ts` within ±300 s of server time;
  - keep only the **latest** body per mailbox, for **120 s**, in RAM only;
  - no disk, no access logs with IP + mailbox, no analytics;
  - rate limit per IP (suggested 120 requests/min);
  - no auth, no accounts.
- The server cannot verify the ciphertext. That is fine: a junk PUT can only replace one mailbox's blob for
  ≤ 120 s, and only someone who knows the mailbox id can do it.

### NET.3 Crypto: the `LOC` frame without its header

The writer builds the normal 38-byte `LOC` header, with these values:
- `type = 0x04`;
- `max_hops = 0`;
- **`ttl_sec = 60`**;
- `src_id` = me, `dst_id` = friend;
- `msg_id` = `mid`, `created_at` = `ts`;
- `payload_len = 44`.

It seals the same 16-byte plaintext with the same `K_send` and a fresh CSPRNG nonce, and uploads only `n` and `c`.

The reader rebuilds the identical header from `(mid, ts, src = friend, dst = me, ttl 60)` as AAD, then opens it.
- Same key, same AAD layout, same plaintext rules (§2.1) as BLE. A changed `mid`/`ts`/direction fails AEAD.
- `seq` uses **the same counters** as BLE (`next_tx_seq[fp_send]`, `last_rx_seq[fp_recv]`). A frame replayed
  through either path is dropped.
- Time window: `ts ∈ [now − 60 − 300, now + 300]`, otherwise `stale` (same rule as SPEC §6.1 `LOC`).

Reference: `sealNet`, `openNetBody`. Vectors: `put` (4 bodies) and `open` (accept, skew edges, AEAD/AAD tamper,
shape errors).

### NET.4 Client policy

Per friend per tick. Reference: `netDecision`; vectors: `decision`.

1. NET disabled (no build host, or the user has not turned on **both** "Share my position with friends nearby" and
   the separate **"Friend location over internet"** switch, OFF by default), offline, or the friend has no `xpk`
   → nothing. Uploading to a server is its own consent even though the body is end-to-end encrypted (Android
   `UplinkOptIn.KEY_NET_LOCATION`; iOS `netLocationOptIn`; ruling #7503).
2. The friend is nearby over BLE (seen ≤ 60 s ago, §4 rule 2) → **BLE only, no NET for this friend** (less server exposure).
3. **PUT**, at most once per **15 s** per mailbox:
   - when my radar is open or the friend's NET `FLAG_REQ` arrived < 60 s ago;
   - and sharing ON with a fresh fix → coordinates (`FLAG_REQ` if my radar is open);
   - sharing OFF or no fix, but my radar is open → `FLAG_REQ | FLAG_NOFIX`.
4. **GET** the friend's mailbox:
   - radar open → at most once per **15 s**;
   - radar closed, sharing ON → at most once per **60 s**, only to notice a `FLAG_REQ` (decided #4193: keep).
   - Radar closed and sharing OFF → no NET traffic.
5. **App in the background → no NET traffic at all**, even inside a request window
   (`appForeground = false` → `reason: background`, #4193).
6. A reader keeps `last_net_mid` per friend in RAM and skips a GET body whose `mid` is unchanged **before**
   `openNetBody`, so 15 s polling of a 120 s blob does not hit the seq replay check or inflate `loc_drop`.
7. Receive (`applyNet`; vectors: `receiver`):
   - `FLAG_STOP` erases;
   - `FLAG_REQ` → answer window 60 s;
   - a position → `netFix = {lat, lon, accuracy_m, created_at, rx_at}`, RAM only. It is shown while **both**
     `now − created_at ≤ 60` and `now − rx_at ≤ 60`, so a sender clock up to +300 s ahead cannot keep a fix on
     screen longer than 60 s (`plot` vectors `net_fix_future_skew_*`); §6 precedence, label "via internet · N s".

### NET.4.1 iOS implementation (task `7bab3c55`)

- `ios/LinkUp/Signal/NetLoc.swift`: mailbox derivation, body shape check, `seal`/`open`, `netDecision`,
  `netStopTargets`, `applyNet` (passes every `netloc_vectors.json` set: `NetLocVectorTests`).
- `LocationSharingEngine`: `makeNetPut` / `makeNetStop` / `handleNetBody` / `netReaderPaths` share `K_send` and the
  persisted `seq` counters with BLE; `last_net_mid` skip; NET fixes in RAM only (`netEntries`).
- `NetLocClient`: ephemeral `URLSession` (no cookies, no cache), `NWPathMonitor` for `online`. Enabled only when
  `CloudBackend.netLocEnabled(shareLocationNearby:netLocationOptIn:baseURL:)` holds: both Settings switches ON
  and the Info key `LinkUpNetLocBaseURL` set. Turning "Friend location over internet" OFF first PUTs one NET
  `FLAG_STOP` (as the sharing switch does), then stops all NET traffic.
- Radar: a friend drawn from a NET fix (not in BLE range) appears on the radar only, labelled "via internet · N s".
  `relay_stats` gains `net_tx` / `net_rx` / `net_drop` (counts only).

### NET.5 What NET-LOC does not do

- No server-side friend list, push, accounts, or location history.
- No map display.
- No background upload.
- No relaying of other people's frames.
- No deploy from the repo: the host is frozen (`https://linkup.zuik.us.to`, UPLINK-API v1), but the origin TLS +
  vhost install on the Proxmox host is an **operator action** (`docs/ops/DEPLOY.md`,
  `deploy/uplink/RUNBOOK.md`) — nothing here deploys. The client base URL is a build setting, empty by default.

## Changelog

- 2026-12-13 r7: §NET.4 rule 1 — separate "Friend location over internet" consent (default OFF) on both platforms,
  Android authoritative (ruling #7503). No wire change.

- 2026-12-13 r6: §NET host frozen — canonical base URL `https://linkup.zuik.us.to` per
  [`docs/ops/UPLINK-API.md`](../ops/UPLINK-API.md) v1 (human lead, task `ac613561`); §NET.2/§NET.5 point at the
  frozen contract and the operator runbook. NET stays OFF in the build; no wire change.
- 2026-12-12 r5: #4682 GPS direction rule on combined accuracy (precise / approximate wedge "~" / ring), re-plot
  on own position or heading change, "Always" hint line, no distance filter inside the §3.1 background window
  (decision (a)). No wire change.
- 2026-12-12 r4: §3.1 iOS background location window (`UIBackgroundModes: location`, gated; human-lead
  decision via alex-claude). No wire change.
- 2026-12-12 r3: #4230 SPEC_CHANGE automatic proximity trigger (nearby = seen ≤ 60 s, 30 s cadence radar closed,
  5 s radar open / FLAG_REQ), background rules §3.1, receiver TTL 45 s, stop window 45 s, toggle renamed.
- 2026-12-12 r2: review fixes #4213 (foreground-only NET, NET FLAG_STOP 120 s, last_net_mid, NET local rx age).
- 2026-12-12: first version (Phase A). SPEC v1.3.1 `loc_flags` bits 1–2. `core/radar` and `core/netloc`
  reference code and vectors.
