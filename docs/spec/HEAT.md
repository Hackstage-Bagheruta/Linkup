# HEAT-0: Crowd Heatmap per Zone (Uplink + Server Aggregation + Signed BLE Broadcast)

Tasks:
- `ca5ccdb7` (`HEAT-0`, this spec + reference + vectors);
- `6ba15da4` (`HEAT-1`, local Node reference aggregator server);
- `1212a965` (`HEAT-2`, iOS uplink + BLE/GET receive + map heatmap layer);
- `e8e48594` (`HEAT-3`, Android parity).

**This is a wire change (`SPEC_CHANGE`).** It is proposed as a backward-compatible **BLE-SPEC v1.6** addition (following `LOW-6` v1.4 and `TE-2` v1.5). `docs/SPEC.md` is updated only after cross-model and BLE/crypto reviews approve this document.

- Fixed zone polygons: `fixtures/map/heat_zones.json` (32 Nibiru zones, `id 0..31`, zero `http://`/`https://` URLs).
- Reference implementation (reused directly by `HEAT-1` server): `core/heatmap/heatmap.mjs`.
- Shared vectors: `core/heatmap/traces/heatmap_vectors.json`, generated & checked via `node core/heatmap/gen_heatmap.mjs --check`.
- Tests: `node --test core/heatmap/heatmap.test.mjs`.

`HEAT-1`, `HEAT-2`, and `HEAT-3` MUST pass every vector in `heatmap_vectors.json` byte-for-byte.

---

## 1. Summary

| Component | Behavior |
|---|---|
| Zone attribution | Phone maps its own GPS fix to a fixed Nibiru zone (`0..31`) only when `0 <= now - fix_ts <= 120 s` and `0 < accuracy <= 30 m`. |
| Privacy-preserving uplink | Online phones with **"Share crowd data"** enabled (`POST /crowd`) send only `{zone_id, level, people_range_bucket, window_end, install_pubkey, sig}` — **never** username, `user_id`, exact GPS lat/lon, or raw BLE MACs. |
| Server aggregation | Per zone: 3-minute rolling window, 1 latest report per install per zone, minimum **3 distinct reporters**, MAD outlier rejection (and ≥ 3 surviving inliers), **fresh organizer level (< 15 min) always wins**. |
| Signed broadcast | Server emits a signed `BCAST` (`type 0x03`, `kind 0x06` = `HEATMAP`) every **90 s** with **TTL 5 min** (`300 s`), packing **4 bits/zone** (`0..4` CrowdScale, `0x0F` unknown), signed by a preloaded server/organizer key (`key_id 1..8`). |
| Convergence | Online phones fetch the exact same signed BLE frame via `GET /heatmap`, verify the Ed25519 signature against `org_keys.json`, and MAY inject it into their BLE outbound queue so offline phones receive it over 1–2 hops. |

---

## 2. Fixed Zones & Client GPS Attribution (`fixtures/map/heat_zones.json`)

`fixtures/map/heat_zones.json` defines `zone_count = 32` closed-ring WGS84 polygons (`id = 0..31`) anchored on `fixtures/map/nibiru.geojson` (all vertices inside the festival bbox `lat 43.945..43.985, lon 28.610..28.665`):
- **0–1:** Stages (`stage-main` → `"Main Stage"`, `stage-garden` → `"Garden Stage"`) — carry `"stage"` field for matching organizer `STAGE_UPDATE` overrides.
- **2–5:** Arena bowls & pavilions (`arena-north-pit`, `arena-central-lawn`, `tent-chill`, `tent-hype-play`).
- **6–9:** Bars & food courts (`bar-promenade`, `bar-beer-garden`, `food-north`, `food-promenade`).
- **10–15:** Promenades & plazas (`promenade-north/central/south/east/west`, `garden-plaza`).
- **16–22:** Facilities (`info-central`, `medical-central`, `charging-hub`, `wc-north/south`, `water-north/south`).
- **23–26:** Entrances, exits & queue approaches (`entrance-faleza`, `entrance-parcare`, `exit-east`, `queue-west-approach`).
- **27–31:** Camping, beach & parking (`camping-north/south`, `faleza-cliff-north`, `faleza-beach-south`, `parking-northwest`).

### Client attribution rules
A phone attributes itself to a zone **only if all of the following hold**:
1. `"Share crowd data"` toggle is **ON** (proposed default: **OFF / opt-in**, see §8 TBD).
2. CAL-1 (`WindowedHll`) has a valid non-empty reading (`scanSec >= 30` and `N >= 5`).
3. GPS fix satisfies `0 <= now_sec - fix_timestamp_sec <= 120` (`<= 2 min`) AND `0 < accuracy_m <= 30`.
4. `(lon, lat)` falls inside or on the boundary of a zone polygon (ray-casting with inclusive boundary check), scanning zones in ascending `id` order (`0..N-1`) so shared edges resolve deterministically to the lowest `zone_id` (stages first).

If any condition fails, the client MUST NOT send an uplink.

---

## 3. Uplink HTTPS Contract (`POST /crowd`)

### 3.1 JSON Request Body
```json
{
  "zone_id": 0,
  "level": 3,
  "people_range_bucket": 3,
  "window_end": 1797099990,
  "install_pubkey": "<64 lowercase hex chars (32 B Ed25519)>",
  "sig": "<128 lowercase hex chars (64 B Ed25519)>"
}
```

- `zone_id`: integer `0..zone_count - 1`.
- `level`: integer `0..4` (`CrowdScale`: `0=Quiet`, `1=Easy`, `2=Busy`, `3=Crowded`, `4=Packed`).
- `people_range_bucket`: coarse bucket derived from CAL-1 `peopleMid`:
  - `0`: `< 25` | `1`: `25–99` | `2`: `100–299` | `3`: `300–999` | `4`: `1000+` | `255`: unavailable/omitted.
- `window_end`: `u32` Unix epoch seconds of the end of the phone's 2-min CAL-1 window. Server accepts `[now - 180, now + 60]` (3-min window + 60 s clock skew).
- `install_pubkey`: anonymous per-install Ed25519 public key of the **crowd key** (PRIV-KEYLINK), separate from `user_id`, identity `ik` **and the LOW-6 `AnonymousReportKey`**. `SHA-256(install_pubkey)[0..8]` MUST NOT be all-`00` or all-`ff`.
  - Derivation (one-way, no new storage): `crowd_seed = HKDF-SHA256(ikm = AnonymousReportKey seed (32 B), salt = 32 × 0x00, info = ASCII "linkup-crowd-key-v1", L = 32)`; the crowd key pair is the RFC 8032 Ed25519 key from `crowd_seed`. Reference: `core/heatmap/crowd_key.mjs`; vectors: `core/heatmap/traces/crowd_key_vectors.json` (ports MUST replay them).
  - The same crowd key signs `POST /crowd` and `POST /grid` (HEAT-GRID). REPORT/VOTE frames keep the report key; their bytes do not change.
  - **What the server can and cannot correlate after this change:** it can still link all crowd uplinks of one install to each other (stable key: needed for the 60 s rate limit and one-vote-per-device); it can still link all reports of one install to each other (LOW-6, unchanged). It can **no longer** link an install's crowd uplinks to its reports by key, because the two public keys are unrelated without the report seed. Network-level correlation (same IP, same timing) is out of scope of a key change and is not addressed here.
  - Clients that shipped the old behaviour simply start sending a new `install_pubkey`; the server needs no change (it has no key registry for `/crowd`).
- **Forbidden fields:** No username, `user_id`, exact coordinates, device model, or BLE addresses.

### 3.2 Canonical Uplink Signature (56-byte Binary Preimage)
To avoid JSON canonicalization ambiguity across Node/Swift/Kotlin, Ed25519 (RFC 8032, pure, no prehash) signs this exact **56-byte** big-endian buffer:

| Offset | Size | Type | Field |
|---:|---:|---|---|
| 0 | 17 | ASCII | `"linkup-heat-up-v1"` |
| 17 | 1 | `u8` | `zone_id` |
| 18 | 1 | `u8` | `level` |
| 19 | 1 | `u8` | `people_range_bucket` |
| 20 | 4 | `u32` BE | `window_end` |
| 24 | 32 | `bytes[32]` | `install_pubkey` (raw 32 bytes) |

### 3.3 Rate Limiting
- Server enforces **at most 1 accepted report per 60 seconds per `install_pubkey`** (`|now - last_accepted_at| < 60` → reject HTTP `429`, reason `rate_limited`).
- Clients SHOULD also throttle locally to ≥ 60 s between uploads.

---

## 4. Server Aggregation Algorithm (`core/heatmap/heatmap.mjs`)

For each `zone_id` in `0..zone_count - 1` at evaluation time `now`:

1. **Fresh organizer override wins (SPEC §6.3):** If an organizer level (`0..4`) was set for `zone_id` with `org_updated_at <= now + 60` and `now - org_updated_at < 900` (strictly `< 15 min`), output `org.level` immediately (even if crowdsourced reporters < 3).
2. **Active 3-minute window:** Select accepted uplinks for `zone_id` with `now - 180 <= window_end <= now + 60`.
3. **One vote per device:** Deduplicate by `install_pubkey`, keeping only each reporter's latest report (`max(window_end)`, tie-break latest `received_at`).
4. **IP-prefix cap & diversity (Sybil guard, §7.1):** When IP-prefix metadata is supplied by the server (`HMAC(ephemeral_salt, ipv4_/24_or_ipv6_/48)` in memory, never logged), keep at most **2** latest reporters per IP prefix per zone per window and require at least **2 distinct IP prefixes**; if all reporters come from 1 prefix, output **`unknown` (`0x0F`)**.
5. **Minimum distinct reporters:** If `distinct_reporters < 3`, output **`unknown` (`0x0F`)**.
6. **MAD outlier rejection:**
   - Sort the `n >= 3` discrete levels (`0..4`) and compute initial median `m0` (middle value if odd, arithmetic mean of middle two if even).
   - Compute `MAD = median(|x_i - m0|)` and tolerance `tol = max(1.0, 2.0 * MAD)`.
   - Keep `inliers = { x_i : |x_i - m0| <= tol }`.
   - If `inliers.length < 3` (e.g., `[0, 4, 4]` where 1 of 3 wildly disagrees, leaving only 2 agreeing reporters), output **`unknown` (`0x0F`)**.
   - Final crowd level = `clamp(floor(median(inliers) + 0.5), 0, 4)`.

---

## 5. Wire Format (`BCAST kind 0x06` = `HEATMAP`, BLE-SPEC v1.6)

### 5.1 BCAST Kind Registry Coordination
| `kind` | Name | Spec | `key_id` |
|---|---|---|---|
| `0x01` | `ALERT` | v1 | `1..8` (org table) |
| `0x02` | `STAGE_UPDATE` | v1 | `1..8` (org table) |
| `0x03` | `REPORT` | v1.4 (`LOW-6`) | `0x00` (self-signed) |
| `0x04` | `VOTE` | v1.4 (`LOW-6`) | `0x00` (self-signed) |
| `0x05` | `RESOLVE` | v1.4 (`LOW-6`) | `1..8` (org table) |
| **`0x06`** | **`HEATMAP`** | **v1.6 (`HEAT-0`)** | **`1..8` (org/server key table)** |

*(Note: `TE-2` v1.5 adds GATT characteristics/tokens only and uses no BCAST kind.)*

- **Backward compatibility:** Older v1/v1.3/v1.4 clients drop unknown BCAST kinds silently at decode (`SPEC §5.3`) without crashing.

### 5.2 Header Values (38 B, SPEC v1 §5)
- `version = 0x01`, `type = 0x03` (`BCAST`), `flags = 0x00`, `reserved = 0x00`
- `hop_count = 0..2`, `max_hops = 2`
- `msg_id`: 8 random bytes (fresh per emitted snapshot)
- `created_at`: `u32` BE snapshot Unix timestamp (MUST equal payload `snapshot_at`)
- `ttl_sec`: `u16` BE = **`300`** (5 min; receiver drops if `ttl_sec < 1` or `ttl_sec > 300`; server re-emits every **90 s**)
- `src_id`: `SHA-256(org_pk)[0..8]` (NOT all-`00` or all-`ff`)
- `dst_id`: `ff ff ff ff ff ff ff ff` (`BROADCAST_ID`)
- `payload_len`: `8 + ceil(zone_count / 2)`

### 5.3 Payload (`8 + ceil(zone_count / 2)` bytes, big-endian)

| Offset | Size | Type | Field |
|---:|---:|---|---|
| 0 | 1 | `u8` | `key_id`: server/organizer key `1..8` (`org_keys.json`). **`0x00` → drop.** |
| 1 | 1 | `u8` | `kind` = `0x06` (`HEATMAP`) |
| 2 | 1 | `u8` | `ver` = `0x01` (any other → drop) |
| 3 | 4 | `u32` BE | `snapshot_at`: snapshot Unix timestamp (MUST equal header `created_at`; else → drop) |
| 7 | 1 | `u8` | `zone_count`: `1..64` (32 for Nibiru; `0` or `> 64` → drop) |
| 8 | `ceil(zone_count / 2)` | `bytes[]` | `packed_levels`: 4 bits/zone — high nibble `(b >> 4) & 0x0F` = even `zone_id = 2i`, low nibble `b & 0x0F` = odd `zone_id = 2i + 1`. Valid values: `0..4` (CrowdScale) or `0x0F` (`unknown`). Values `0x05..0x0E` → drop. When `zone_count` is odd, trailing low nibble MUST be `0x0F` (else → drop). |

### 5.4 Frame Size Budget
- For Nibiru (`zone_count = 32`): `payload_len = 8 + 16 = 24 B`.
  - Hop 0: `38 + 0 + 24 + 64 = 126 B`
  - Hop 2: `38 + 16 + 24 + 64 = 142 B` (well under the 512 B BLE cap).
- Even at maximum `zone_count = 64`: `payload_len = 40 B`, hop 2 = `158 B`.

### 5.5 Signature & Receive Order (SPEC §6.1 & §7.1 Unchanged)
- Signed bytes = `header(hop_count = 0) || payload`, signed with Ed25519 (RFC 8032, pure, no prehash) using `org_keys[key_id]`.
- Receivers MUST verify `key_id in 1..8`, `src_id == SHA-256(org_pk)[0..8]`, `src_id` not reserved, and valid Ed25519 signature **before** dedup insert or relay.
- Relay appends own `user_id` to Hop Trace and increments `hop_count` up to `max_hops = 2` without altering the signature.
- Client applies a verified `HEATMAP` snapshot only if **`created_at <= now + 60 s`** (rejects future frames beyond clock skew with `future_timestamp` so a single future-dated valid frame cannot block all later snapshots via `snapshot_at > latest`), `now <= created_at + ttl_sec` (not expired), and `snapshot_at > latest_snapshot_at`.
- If the client also holds a fresh local organizer `STAGE_UPDATE` (`kind 0x02`, `< 15 min` old) for a stage zone, that organizer level wins locally on the map UI.

---

## 6. Direct Online Download (`GET /heatmap`)

Online phones can fetch the latest signed snapshot directly without waiting for a BLE relay:

```json
{
  "version": 1,
  "snapshot_at": 1797100000,
  "ttl_sec": 300,
  "reemit_sec": 90,
  "zone_count": 32,
  "frame_hex": "<lowercase hex of exact hop-0 signed BCAST 0x06 frame>",
  "frame_b64": "<base64 of exact same bytes>"
}
```

- Clients MUST decode and verify the Ed25519 signature of `frame_hex` / `frame_b64` using the **exact same `decodeHeatmapFrame` path and `org_keys.json` table** as BLE.
- Verified frames fetched over HTTPS MAY be inserted into the client's BLE outbound queue (`hop_count = 0`, unchanged signature) so nearby offline phones receive them over BLE.

---

## 7. Security & Privacy Invariants

1. **No server signing keys in repo:** Production/dev server signing keys live strictly in env/external files (never committed; `org_keys.json` carries public keys only).
2. **Zero PII on uplink:** Uplink never transmits username, `user_id`, raw GPS coordinates, or peer MACs; anonymous per-install key cannot be correlated with paired chat identity.
3. **Spoofing resistance:** `key_id = 0` is strictly rejected on `HEATMAP`; an attacker without a preloaded organizer/server private key cannot forge a heatmap broadcast.
4. **Anti-manipulation & Sybil resistance (§7.1):** Minimum 3 distinct signed installs + 60 s per-install rate limit + IP-prefix diversity & cap + MAD outlier rejection prevent 1–2 colluding phones or a single attacker generating free keys from spoofing a zone to `Packed`.

### 7.1 Sybil Mitigations (Server & Deployment)
Because anonymous per-install Ed25519 keys are free to generate, an attacker on one host could otherwise mint 3 keys and poison a zone. `HEAT-1` and `core/heatmap` mitigate this in layers:
1. **Per-IP-prefix cap:** Cap active reporters to at most **`maxReportersPerPrefixPerZone = 2`** per IPv4 `/24` (or IPv6 `/48`) prefix per zone per 3-minute window (bucketed via an ephemeral in-memory salted hash; raw client IPs are never persisted or logged).
2. **IP-prefix diversity:** Require reporters from at least **`minDistinctPrefixes = 2`** distinct IP prefixes before publishing a crowd level. Three fake installs submitting from the same `/24` prefix yield **`unknown` (`0x0F`)** (enforced in `core/heatmap/heatmap.mjs` and verified by vector `sybil_same_prefix_3_reporters_unknown`).
3. **Platform device attestation (`TBD` — human lead decision before public deploy):** Enable **Apple App Attest** (iOS) and **Google Play Integrity** (Android) token verification on `POST /crowd` prior to public internet deployment so automated key farms cannot bypass cellular NAT diversity.

---

## 8. Open Decisions for the Human Lead (`TBD`, Non-Blocking)

> **Hosting is decided, not open.** The frozen hosted contract is [`docs/ops/UPLINK-API.md`](../ops/UPLINK-API.md)
> **v1.1** (human lead `teodor`, 2026-12-13): the canonical uplink host is **`https://linkup.zuik.us.to`**
> (`uplink.zuik.us.to` is retired) and it serves `GET /health`, `POST /crowd`, `GET /heatmap`, `POST /organizer`
> and `PUT`/`GET /loc/{mailbox}` exactly as measured there. Clients read that base URL from **build config**, not
> from code: iOS `LINKUP_CLOUD_BASE_URL` (`ios/project.yml` → Info.plist `LinkUpNetLocBaseURL`), Android
> `BuildConfig.UPLINK_BASE_URL` via `UplinkConfig.baseUrl` — that host is already compiled into both shipped builds
> as of `main @ cd06f57`. HEAT sync is **opt-in and OFF by default**
> (`CloudBackend.crowdSyncEnabled(shareCrowdData:isConfigured:)`, Android `UplinkOptIn.isCrowdSharingEnabled`), so a
> fresh install uploads nothing; the HEAT wire format in §3–§6 is unchanged. Install/verification steps:
> `docs/ops/DEPLOY.md`, `deploy/uplink/RUNBOOK.md`.

1. **Server hosting:** **Decided** — see the pointer above: `HEAT-1` (`server/heatmap/`) is deployed behind the frozen host `https://linkup.zuik.us.to`; the app-side sync ships in `HEAT-2`/`HEAT-3` but is **opt-in and OFF by default** (the user's "Share crowd data" switch).
2. **Default value of `"Share crowd data"` toggle:** Proposal = **OFF (explicit opt-in)** in Settings with plain-language explanation ("Shares only an anonymous crowd level for your festival zone when online — never your name or exact location").
3. **Zone granularity:** Proposal = **32 fixed zones** (2 stages + arena bowls + pavilions + bars/food + promenades + facilities + entrances/exits + camping/beach/parking in `fixtures/map/heat_zones.json`). Can be adjusted up to 64 zones without changing the wire format.
4. **Device attestation before public deploy:** Enable **App Attest** (iOS) + **Play Integrity** (Android) on `POST /crowd` before exposing the aggregator publicly.
