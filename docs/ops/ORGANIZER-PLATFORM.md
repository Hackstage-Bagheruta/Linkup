# LinkUp Organizer Platform — spec v1

Task: **`ca41bd00` ORG-SPEC** (this document). Sibling tasks: `d2fa3447` ORG-BACKEND, `f27a7b4e` ORG-WEB,
`f0ff4363` ORG-IOS, `4971d189` ORG-ANDROID, `4bbac11d` ORG-REPORTS-SYNC.
Branch: `docs/organizer-platform-spec`. Status: **v1 — implementation contract for four agents.**

This is the document the four coding agents work against. It does not invent a protocol: reports and votes are
**LOW-6**, announcements are **BLE-SPEC §5.3/§5.4**, the heat surface is **UPLINK-API v1.1**, and the test
organizer key is **SPEC §7.2**. What the platform adds is the *hosted* side: a desk API, a device sync API, a
storage model, and the deployment story.

---

## 0. Provenance — read this first

The ORG-SPEC dispatch carried no `CONTRACT v0` text (no spec in the task, no bus task record, no
`docs/organizer-platform-spec` branch, no prior `ORGANIZER-PLATFORM.md` in the repository or on any branch).
Rather than stall four agents, v1 was reconstructed from sources that **do** exist and are already coded
against, and every section below is labelled with how much authority it carries:

| Label | Meaning |
|---|---|
| **[FROZEN]** | Pinned by merged spec + merged code. Changing it is a `SPEC_CHANGE`: `docs/spec/LOW-6.md`, `docs/SPEC.md` §5/§7, `docs/ops/UPLINK-API.md` v1.1, `core/reports/report.mjs`, `core/heatmap/heatmap.mjs`. |
| **[V0]** | CONTRACT v0 surface, recovered from the in-flight clients (see below). Authoritative until the lead says otherwise, but not byte-checked against a spec text. |
| **[OPEN]** | v0 does not reach it, or it was not in this dispatch. Pinned here as a *default* so coding can proceed; the lead may override. |
| **[SUPERSEDED]** | Contradicted by a merged spec. Do **not** implement. |

Recovery sources for **[V0]**: `~/.cache/wt-org-android/android/app/src/main/java/org/linkup/app/protocol/OrgReport.kt`
(task `4971d189`, cites "CONTRACT v0": `/device/v1/*` paths, bearer install token), plus the lead's correction
message in task `ca41bd00` (auth, `/org/v1` vs `/device/v1`, announcements, heat proxy, venues, errors, storage,
privacy, deployment = human step). Open items are collected in §15 and were raised with the lead on the bus
(`[task:ca41bd00] NEED`, msg 7305) before this document was frozen.

---

## 1. Scope

The organizer platform is the **hosted, online** counterpart of the offline product:

- **Desk (web, `organizer-web/`)**: organizers see live reports on a map, confirm/escalate, resolve, publish
  announcements, and steer the crowd heatmap.
- **Device sync (apps)**: phones that do have connectivity exchange the *same signed frames* they would relay
  over BLE, so online and offline crowds converge (LOW-6 §6).
- **Heat**: the desk writes zone overrides; phones fetch the signed heatmap.

What is **not** the platform's job: changing any BLE byte layout. A phone with no network must behave exactly as
today (BLE-only). Every hosted exchange is an *addition* layered on frames that are already verifiable.

---

## 2. Domain model

```
Venue (1) ──< Zone (0..63, 32 bundled today) ──< HeatLevel (organizer override, 15 min freshness)
  │
  ├──< Announcement (signed BCAST 0x01 alert | 0x02 stage update)  → published to devices
  │
  ├──< Report (LOW-6 REPORT 0x03: category 0..9, GPS fix, created_at, reporter anon key)
  │        ├──< Vote (LOW-6 VOTE 0x04: yes/no, report_id, voter anon key)
  │        └──< Resolution (LOW-6 RESOLVE 0x05, signed by an organizer key 1..8)
  │
  └──< OrganizerKey (key_id 1..8 → Ed25519 public key, `org_keys.json`, SPEC §7.2)
```

| Entity | Identity | Owner of truth |
|---|---|---|
| Venue | deployment-scoped (one venue per install in v1) | **[OPEN]** field set (§15.3) |
| Zone | `zone_id` `0..63` (bundled fixture has **32**) | `fixtures/map/heat_zones.json`, HEAT §2 |
| Heat level | `0..4` or `unknown` (`0x0F`) | HEAT §4, `GET /heatmap` signed frame |
| Announcement | `msg_id` (8 B) of the signed BCAST | SPEC §5.3/§5.4 |
| Report | `report_id` = the REPORT frame's `msg_id` | **LOW-6** §2.2/§4 |
| Vote | `(report_id, voter anon key)` — first vote wins | **LOW-6** §4.2 |
| Resolution | `report_id`, signed by organizer `key_id` 1..8 | **LOW-6** §2.2/§2.3 |
| Organizer key | `key_id` `1..8` | SPEC §7.2 (`org_keys.json`, max 8 keys) |

**Reports are LOW-6, not a new invention.** `core/reports/report.mjs` is the reference implementation and the
only definition of the REPORT/VOTE/RESOLVE payloads; `docs/spec/LOW-6.md` is the source of truth (§8).

---

## 3. Roles, auth, key model

| Actor | Credential | What it may do | Notes |
|---|---|---|---|
| **Attendee device** | bearer **install token** = the install's anonymous Ed25519 public key, 64 lowercase hex **[V0]** | `POST /device/v1/frames` (REPORT/VOTE it originates or relayed frames it received), `GET /device/v1/reports/active`, `GET /device/v1/announcements`, `GET /device/v1/heatmap` | No accounts, no cookies, no registration endpoint. The token is the LOW-6 anonymous reporting key (`AnonymousReportKey`, LOW-6 §5), which is already the HEAT `install_pubkey`: one install identity, no new secret. |
| **Organizer (phone)** | unlocked organizer key in the device's key table (`key_id` 1..8, SPEC §7.2 + QR import §8.2) | sees the report list/map, taps Resolve (emits a real `RESOLVE` BCAST), publishes announcements over BLE | LOW-6 §5 last bullet. Works offline; no desk account needed. |
| **Desk session** | `POST /org/v1/session` → session token (HttpOnly cookie or `Authorization: Bearer`) **[OPEN — exact mechanism, §15.2]** | everything under `/org/v1` | Server-side secret, never in the repo; rate-limited login; no third-party IdP in v1. |
| **Desk → signed artifacts** | the **organizer signing key** (`key_id` 1..8, Ed25519 seed in the env file) | signs announcements and RESOLVE frames on behalf of the desk | Same key table phones trust. A desk that cannot sign can only *read*. |
| **Service → heat** | `HEAT_ORGANIZER_TOKEN` bearer (UPLINK-API §8) | `POST /organizer` zone override | Constant-time compare; endpoint answers `403 organizer_disabled` when unset. |

Rules:

1. **[FROZEN]** Every artifact a phone accepts is signed and verified exactly as SPEC §7.1 / LOW-6 §2.3.
   The desk never sends an unsigned "trust me" instruction.
2. **[FROZEN]** `key_id 1..8` only; `key_id 0` is self-signed (REPORT/VOTE) and is rejected for
   announcements, RESOLVE and HEATMAP.
3. **[V0]** Device auth is a bearer install token; **there is no device account, no password, no e-mail**.
4. **[OPEN]** Desk role granularity beyond "can sign" vs "read-only" (e.g. per-role resolve rights) — §15.2.
5. Secrets (`HEAT_SIGNING_SEED_HEX`, organizer seed, `HEAT_ORGANIZER_TOKEN`, desk session secret) live in
   `/etc/linkup-uplink/uplink.env` (`root:root 0600`), never in the repo (UPLINK-API §9.1, RUNBOOK §4.2).

---

## 4. Shared transport, errors, storage

**[FROZEN]** inherited from UPLINK-API v1.1 §3 and reused unchanged:

| Rule | Value |
|---|---|
| Scheme | HTTPS only, JSON bodies, `cache-control: no-store`, `x-content-type-options: nosniff` |
| Error envelope | `{"error":"<lowercase snake_case>"}` with an HTTP status; never HTML, never nested |
| Body caps | **4096 B** generic, **2048 B** for `/loc/{mailbox}`; over the cap → `413 {"error":"body_too_large"}` |
| Bad JSON | `400 {"error":"invalid_json"}`; empty body → `400 {"error":"empty_body"}` |
| Unknown path | `404 {"error":"not_found"}`; wrong method on a real path → `405 {"error":"method_not_allowed"}` + `Allow` |
| Internal failure | `500 {"error":"internal"}` (no stack traces) |
| CORS | reference server emits `*`; **[OPEN]** allow-list for `/org/v1` (§15.2) |

Additional codes used by this platform (all **[V0]**/derived from the frame validators):

| Status | `error` | Cause |
|---|---|---|
| `400` | `<LOW-6 decode reason>` | reported verbatim from the frame validator: `bad_signature`, `bad_src_id`, `outside_bounds`, `category`, `bad_payload_len`, `bad_ttl`, `bad_version`, `bad_kind`, … (LOW-6 §2.4, `core/reports/report.mjs`) |
| `400` | `frame_hex_invalid` | `frame` is not lowercase hex / wrong length |
| `401` | `unauthorized` | missing/invalid device install token or desk session |
| `403` | `forbidden` · `not_signer` | session is read-only · desk tried to sign with a key it does not hold |
| `409` | `duplicate_report` | `report_id` already known (idempotent replay is still `accepted: true`, see §5.1) |
| `429` | `rate_limited` | LOW-6 §4 limits (3 REPORTs / 600 s / device), or an edge limit |
| `503` | `report_sync_unavailable` | hosted sync not configured (the shipped, offline-only case) |

**Storage [OPEN — §15.4]** default pinned for v1 so the backend can start:

- **Frames and derived report state live in RAM** (same discipline as `server/heatmap/server.mjs`), rebuilt from
  posted frames; a restart loses them and devices re-post (`since`-based fetch heals).
- **Announcements persist** to a single JSON file on disk (they must survive a restart; they are public and
  signed), max 200 records, oldest dropped.
- **Desk annotations** (organizer-only, §8.4) are RAM + same file, TTL = the report TTL.
- No PII store exists. No database server is required in v1.

---

## 5. Device API — `/device/v1` **[V0 namespace; bodies FROZEN by LOW-6 §6]**

Phone endpoints. Sync is **off** in the shipped builds (no base URL) until the client change lands; this section
is what those clients implement.

### 5.1 `POST /device/v1/frames` — post a signed frame **[FROZEN body]**

LOW-6 §6 verbatim, mounted under the platform namespace:

```json
{"frame":"<hex of the exact signed BCAST frame: REPORT 0x03, VOTE 0x04 or RESOLVE 0x05>"}
```

Response:

```json
{"accepted": true, "msg_id": "<16 hex>"}
{"accepted": false, "reason": "<decode reason>"}
```

- The server verifies the frame **exactly as LOW-6 §2.3/§2.4** (header, bounds, `src_id == SHA-256(pk)[0..8]`,
  Ed25519 signature, category, TTL rules) and applies **§4 state rules** (dedup, rate limit, first-vote-wins,
  auto-expiry, resolve-wins).
- Idempotency is by `msg_id`: re-posting a frame already applied answers `{"accepted": true}` without double
  counting. A device may therefore retry freely.
- Clients post frames they originate **and** frames they received over BLE (that is how an offline reporter's
  report reaches the desk).
- `429 {"error":"rate_limited"}` when a device exceeds **3 REPORTs / 600 s** — the same rule clients enforce
  locally (`canSendReport`), so a well-behaved client never sees it.
- Frames are capped by the 4096 B generic body cap (a hop-0 REPORT is 146 B, hop-2 162 B — SPEC/LOW-6 §2).

### 5.2 `GET /device/v1/reports/active?since=<unix>` — read state **[FROZEN shape]**

LOW-6 §6:

```json
{
  "server_time": 1797100000,
  "reports": [
    {"report_id":"<16 hex>","category":1,"lat":"43.971234","lon":"28.633210",
     "created_at":1797099800,"expires_at":1797101600,"yes":4,"no":0,"status":"escalated"}
  ],
  "frames": ["<hex>", "…"]
}
```

- `lat`/`lon` are **6-decimal strings** (never floats — no binary drift between Node/Swift/Kotlin).
- `status` ∈ `active | escalated | expired | resolved` (LOW-6 §4.4).
- `frames` are the signed frames the server holds: the client **verifies and applies them exactly as if they
  arrived over BLE**, then may relay them. This is the convergence mechanism; counts become exact
  (`yes`/`no`) instead of the "~N" approximate BLE counts.
- `since` filters by `created_at`; a client that has been offline passes its last seen timestamp.

### 5.3 `GET /device/v1/announcements?since=<unix>` — fetch announcements **[V0 path, shape OPEN — §15.5]**

Pinned default so the clients can code:

```json
{"server_time":1797100000,
 "announcements":[
   {"msg_id":"<16 hex>","kind":"alert","key_id":1,"created_at":1797099900,"ttl_sec":1800,
    "frame_hex":"<hex of the exact signed BCAST 0x01 frame>"}
 ]}
```

- The phone **verifies `frame_hex` with `org_keys.json` and the same decode path as BLE**, applies expiry, then
  renders; a verified frame MAY be injected into the BLE outbound queue so offline phones receive it (§7).
- `kind` is a convenience mirror of the frame's payload byte; the authoritative value is inside the frame.

### 5.4 `GET /device/v1/heatmap` — heat proxy **[V0 "heat proxy"]**

Returns the **identical** envelope as UPLINK-API §6.3 (`version, snapshot_at, ttl_sec, reemit_sec, zone_count,
frame_hex, frame_b64`) so a client has one decoder. The platform proxies or re-signs nothing; the frame stays
signed by the HEAT key `key_id` 1..8 and is verified against `org_keys.json`.

### 5.5 `POST /device/v1/reports` — **[SUPERSEDED]**

The `/device/v1/reports` DTO in `OrgReport.kt` (fields `note`, `photo_b64`, `severity`, `coarse_lat`/`coarse_lon`,
`zone_id`) predates the LOW-6 correction. It is **not** part of v1: LOW-6 §5 forbids free text and personal data,
the REPORT frame carries the phone's GPS fix at 1e-6 inside the festival bbox, and urgency comes from the
category's vote threshold, not from a client-chosen severity. Use `POST /device/v1/frames` (§5.1).

---

## 6. Desk API — `/org/v1` **[V0 namespace; shapes OPEN where marked]**

Browser-facing. Every route requires a desk session (§3) and returns the shared error envelope (§4).
Nothing here is reachable from a device token; nothing under `/device/v1` is reachable from a desk session.

| # | Method | Path | Purpose | Body / query | Status |
|---|---|---|---|---|---|
| 1 | `POST` | `/org/v1/session` | log in, create session | `{"secret":"<desk password>"}` **[OPEN §15.2]** | V0 |
| 2 | `DELETE` | `/org/v1/session` | log out | — | V0 |
| 3 | `GET` | `/org/v1/reports` | desk feed | `?status=&category=&since=` | V0 (fields = §5.2 + annotations) |
| 4 | `POST` | `/org/v1/reports/{report_id}/resolve` | resolve → signs a RESOLVE frame | `{}` | V0 (frame FROZEN) |
| 5 | `POST` | `/org/v1/reports/{report_id}/annotation` | organizer-only note | `{"text":"<≤280 chars>"}` **[OPEN §15.6]** | OPEN |
| 6 | `POST` | `/org/v1/announcements` | publish an announcement | `{"kind":"alert","text":"…"}` or `{"kind":"stage","stage":{…}}` | V0 (frame FROZEN) |
| 7 | `GET` | `/org/v1/announcements` | published history | `?since=` | V0 |
| 8 | `POST` | `/org/v1/heat/{zone_id}` | zone override | `{"level":0..4|null}` | V0 (delegates to UPLINK-API `POST /organizer`) |
| 9 | `GET` | `/org/v1/heat` | current signed heatmap | — | V0 (proxy of `GET /heatmap`) |
| 10 | `GET` | `/org/v1/venues` | venues of this deployment | — | OPEN §15.3 |
| 11 | `GET` | `/org/v1/whoami` | session identity + signer `key_id` | — | OPEN §15.2 |

Details that are frozen regardless of v0's route list:

- **#4 Resolve** MUST emit a real LOW-6 RESOLVE frame: payload 11 B (`key_id` 1..8, `kind 0x05`, `ver 0x01`,
  `report_id`), header `ttl_sec 21600`, `src_id = SHA-256(org_pk)[0..8]`, `dst_id = BROADCAST_ID`, trailing
  64 B Ed25519 signature over the SPEC §7.1 preimage. It is broadcast over BLE to phones *and* to `/device/v1`.
  Resolving must be idempotent per `report_id`.
- **#6 Announcements** MUST produce a signed BCAST §5.3/§5.4 frame (§7 below). The desk never "sends text": it
  signs a frame.
- **#8 Heat** MUST respect the existing freshness rule: an override wins for `now - updated_at < 900` s with
  `updated_at <= now + 60` (HEAT §4 step 1, UPLINK-API §6.4).
- Every write answers with the artifact it created (`msg_id`, `frame_hex`, `created_at`) so the desk can show
  exactly what went out.

---

## 7. Announcement frame format + Ed25519 preimage **[FROZEN — SPEC §5.3/§5.4/§7.1]**

An announcement is a **BCAST** (`type 0x03`) whose payload starts with `key_id` and `kind`:

```
payload (payload_len 3..394)
 offset 0  u8          key_id   1..8  (organizer key, org_keys.json; 0x00 → drop)
 offset 1  u8          kind     0x01 = alert text | 0x02 = stage update JSON
 offset 2  payload_len-2  UTF-8 body
             alert : 1..200 bytes of text
             stage : JSON object 1..392 bytes, schema SPEC §5.4
```

Stage JSON (SPEC §5.4) — `stage` and `act` required, `next`/`queue_min`/`crowd` optional:

```json
{"stage":"Main","act":"Band Name","next":"Other Band","queue_min":12,"crowd":3}
```

Header (38 B, SPEC §5.1) for an announcement the desk publishes:

| Field | Value |
|---|---|
| `type` / `flags` | `0x03` / `0x00` |
| `hop_count` / `max_hops` | `0` on emit, `2` max on relay |
| `msg_id` | 8 random bytes (**the announcement id**) |
| `created_at` | publish time, `u32` BE |
| `ttl_sec` | `u16` BE; **[OPEN]** default **1800** (SPEC allows 1..21600; the desk should not publish longer than the shift) |
| `src_id` | `SHA-256(org_pk)[0..8]` — MUST equal the first 8 bytes of the SHA-256 of the signing key |
| `dst_id` | `ffffffffffffffff` (`BROADCAST_ID`) |
| `payload_len` | `2 + body.length` |

**Preimage (the only thing signed):**

```
signed_bytes = header(38 B, with hop_count forced to 0x00) || payload(payload_len B)
```

- Ed25519, RFC 8032, **pure, no prehash, no context**; 64-byte signature appended **after** the payload and
  **not** counted in `payload_len`. Hop Trace and the signature are excluded, so relays can append hops without
  invalidating it (SPEC §7.1).
- Receivers verify `key_id ∈ 1..8`, `src_id == SHA-256(org_pk)[0..8]`, expiry (`now ≤ created_at + ttl_sec`,
  `created_at ≤ now + 300`) and the signature **before** dedup insert or relay (SPEC §6.1).

Worked example (test key `key_id 1` from SPEC §7.2; **illustrative, not a shared vector** — canonical vectors are
`docs/SPEC.md` §9 and `core/reports/traces/report_vectors.json`), built with `encodeHeader`/`signedBytes` from
`core/reports/report.mjs`:

```
text        "Gate 3 is closed, use Gate 4"   28 bytes
payload_len 30        (key_id 01, kind 01, then 28 body bytes)
preimage    68 B     010300000200a1b2c3d4e5f607186b1d91e0070821fe31dfa154a261ffffffffffffffff001e0101
                     47617465203320697320636c6f7365642c2075736520476174652034
frame       132 B    <preimage> || <64 B signature>
org_pk      d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a
org src_id  21fe31dfa154a261        ← matches SPEC §7.2 exactly
```

Cross-checks performed: the `src_id` above is the value published in SPEC §7.2; the header field order/widths
(`type,flags,hop,max_hops,msg_id[8],created_at u32,ttl u16,src_id[8],dst_id[8],payload_len u16` = 38 B) match
`encodeHeader` in `core/reports/report.mjs` and SPEC §5.1; `0x01` alert ≤200 B and `0x02` stage JSON ≤392 B match
SPEC §5.3; `BROADCAST_ID` matches `REPORT_CONSTANTS.broadcastId`.

---

## 8. Reports: LOW-6 is the source of truth **[FROZEN]**

### 8.1 What the platform must not respecify

| Item | Authority |
|---|---|
| REPORT `0x03` payload (44 B: `key_id 0x00`, `kind 0x03`, `ver 0x01`, `category`, `lat_e6`, `lon_e6`, `reporter_pk[32]`) | LOW-6 §2.2, `core/reports/report.mjs` |
| VOTE `0x04` payload (44 B: `vote 1|0`, `report_id[8]`, `voter_pk[32]`) | LOW-6 §2.2 |
| RESOLVE `0x05` payload (11 B, organizer `key_id` 1..8, signed by the **LOW-5** organizer key table) | LOW-6 §2.2/§2.3 |
| Signature / `src_id` rules | SPEC §7.1, LOW-6 §2.3 |
| Festival bbox `lat 43.945..43.985`, `lon 28.610..28.665` (inclusive) | LOW-6 §2.2, MEET-1 §1 |
| 50 m "Is this still valid?" prompt, one vote per report per device, never own report | LOW-6 §4/§5 |

### 8.2 Categories, thresholds, TTL (LOW-6 §3 — **10 categories, codes 0..9**)

| `category` | id | Yes threshold | TTL |
|---:|---|---:|---|
| 0 | `overcrowding` | 10 | 30 min (1800 s) |
| 1 | `medical` | 3 | 30 min |
| 2 | `fight` | 3 | 20 min (1200 s) |
| 3 | `lost_person` | 3 | 60 min (3600 s) |
| 4 | `fire_smoke` | 3 | 30 min |
| 5 | `blocked_exit` | 10 | 60 min |
| 6 | `toilets_unusable` | 25 | 3 h (10800 s) |
| 7 | `no_water` | 25 | 3 h |
| 8 | `spill_flooding` | 25 | 2 h (7200 s) |
| 9 | `long_queue` | 25 | 30 min |

> **Category count:** the `ca41bd00` correction says "12 fixed categories / `category 0..11`". LOW-6 §1 states
> the human lead removed two of them → **10**, and `core/reports/report.mjs` validates `category 0..9`,
> `10..255 → drop` (the shared vectors even decode-test `category 10 and 255` as errors). v1 therefore freezes
> **0..9** and marks the 12-category claim **SUPERSEDED by LOW-6**. Raised with the lead before freezing (bus
> `[task:ca41bd00] NEED`, msg 7305); if the lead re-adds codes 10/11 it is a LOW-6 `SPEC_CHANGE` (`ver` bump),
> not a platform change.

Status rules the desk must render exactly (LOW-6 §4.4, first match wins): `resolved` → `expired`
(`now ≥ created_at + TTL` **or** `no > yes + 1`; the reporter counts as one Yes) → `escalated`
(`yes ≥ threshold`, i.e. **Confirmed**) → `active`. Only `active`/`escalated` show on the map; the desk shows
`resolved`/`expired` behind a filter.

### 8.3 Anti-abuse (server applies the same rules as phones)

- **3 REPORTs per reporter `src_id` per 600 s** (symmetric window); the 4th → `rate_limited`.
- **1 VOTE per (report, voter `src_id`)**; the reporter's own vote is ignored; votes for an unseen report wait in
  a buffer (cap 1024, oldest dropped).
- Duplicate `report_id` / `msg_id` → idempotent, never double counted.
- **[OPEN]** per-device attestation (App Attest / Play Integrity) — LOW-6 §5.1 says the server may add it later
  without a wire change; still a human-lead decision (UPLINK-API §13.1).

### 8.4 No free text on reports; desk annotation is organizer-only

- **[FROZEN]** LOW-6 §5: "No personal data, no free text: frames carry only the category, the position, the time
  and the anonymous key." A report **must not** carry a note, a photo, a name, a severity or a device model.
- Therefore the v0 DTO's `note` (≤280 chars), `photo_b64` (≤96 000 chars) and `severity` are **[SUPERSEDED]**
  (`OrgReport.kt` §5.5).
- If the desk needs its own note ("crew assigned", "gate re-opened"), it is a **desk-side annotation** attached to
  a `report_id`, visible only to organizers, with retention = the report's TTL and no attendee-visible path.
  Shape and retention are **[OPEN]** (§15.6); default pinned: ≤280 chars, RAM + `annotations.json`, purged with
  the report.

---

## 9. Retention, rate limits, storage numbers

| # | Quantity | Value | Authority |
|---:|---|---|---|
| 1 | REPORT rate limit | **3 / 600 s / reporter `src_id`** (symmetric window) | LOW-6 §4.1 |
| 2 | VOTE limit | **1 per (report, voter)**, first wins; own vote ignored | LOW-6 §4.2 |
| 3 | Pending-vote buffer | 1024 (oldest dropped) | `MAX_PENDING_VOTES` |
| 4 | Report lifetime | category TTL (§8.2) | LOW-6 §3 |
| 5 | Report auto-expiry | `no > yes + 1` or TTL | LOW-6 §4.4 |
| 6 | RESOLVE `ttl_sec` | **21600** | `resolveTtlSec` |
| 7 | VOTE `ttl_sec` | `min(3600, expires_at − now)`, ≥ 1 | `maxVoteTtlSec` |
| 8 | Dedup window (frames) | `created_at + ttl_sec + 300`, cap 4096, evict earliest-expiring | SPEC §6.1 step 5 |
| 9 | Device dedup of returned frames | by `msg_id`, same as BLE | LOW-6 §6 |
| 10 | Announcement retention (server) | **[OPEN §15.5]** default: 200 records / oldest dropped; `created_at + ttl + 300` bound | this doc |
| 11 | Announcement alert body | 1..**200** UTF-8 bytes | SPEC §5.3 |
| 12 | Announcement stage JSON | 1..**392** bytes | SPEC §5.3/§5.4 |
| 13 | Announcement `ttl_sec` default | **[OPEN]** 1800 (range 1..21600) | this doc |
| 14 | Heat snapshot TTL / re-emit | **300 s / 90 s** | UPLINK-API §9 |
| 15 | Heat aggregation window | 180 s; 3 distinct reporters; organizer override fresh < 900 s | HEAT §4 |
| 16 | Zone override freshness | `now − updated_at < 900`, `updated_at ≤ now + 60` | HEAT §4 step 1 |
| 17 | `/loc` mailbox | 120 s TTL, 120 req/min/IP, 2048 B | UPLINK-API §9 |
| 18 | Generic body cap | 4096 B → `413` | UPLINK-API §3 |
| 19 | Desk login attempts | **[OPEN §15.2]** default 10 / 15 min / IP | this doc |
| 20 | Desk session lifetime | **[OPEN §15.2]** default 12 h idle, 7 d absolute | this doc |
| 21 | Mailbox / RAM caps | `/loc` 50 000 mailboxes; rate table pruned per request | UPLINK-API §9 |
| 22 | Storage | frames + report state **RAM**; announcements + annotations a single JSON file; no DB | §4, §15.4 |

---

## 10. Desk screens (`organizer-web/`)

Inventory derived from the existing prototype (`organizer-web/index.html` sections 01–03, `domain.js`) plus the
LOW-6 organizer capability. The prototype is the visual baseline; the mock service is replaced by `/org/v1`.

| # | Screen / panel | Content | Source | Status |
|---|---|---|---|---|
| 1 | **Report map** (01) | zone polygons (`fixtures/map/nibiru.geojson`), report dots by category icon, escalation styling, "~N" vs exact counts | `/org/v1/reports`, `/org/v1/heat` | prototype exists |
| 2 | **Incoming reports** (02) | list with text filter, status filter (`active/escalated/resolved/expired`) and category filter; newest first | `/org/v1/reports` | prototype exists |
| 3 | **Report detail** | category label, position (6 dp), `created_at`, exact `yes`/`no`, status, threshold; **Resolve** button; annotation field (organizer-only) | `/org/v1/reports/{id}/resolve`, `…/annotation` | partial |
| 4 | **Escalations queue** | only `escalated` (Confirmed) reports, oldest first — the operational hit list | `/org/v1/reports?status=escalated` | **[OPEN]** new panel (v0 mentions the desk list) |
| 5 | **Announcement composer** (03) | alert text (≤200 UTF-8 bytes, live counter) **or** stage update (`stage`,`act`,`next`,`queue_min`,`crowd`); publish → shows the signed frame id and state | `POST /org/v1/announcements` | prototype has a mock gateway |
| 6 | **Announcement history** | what was published, when, by which `key_id`, `msg_id` | `GET /org/v1/announcements` | **[OPEN]** |
| 7 | **Heat control** | zone list + `0..4` override / clear, freshness countdown (15 min) | `POST /org/v1/heat/{zone_id}` | **[OPEN]** |
| 8 | **Keys & session** | signer `key_id` + 8-hex fingerprint (`OrganizerKeyFingerprint`), session state, log out | `GET /org/v1/whoami` | **[OPEN]** |
| 9 | **Venue** | which venue/zone fixture this deployment serves | `GET /org/v1/venues` | **[OPEN]** |

The desk is a **web app served from the same origin** (`https://linkup.zuik.us.to/`, static files under
`/opt/linkup-uplink/site`), so `/org/v1` is same-origin and CORS stays closed for the desk. The prototype's
local-storage state is demo-only and is not part of v1 (§13).

---

## 11. Phone flows

**Report (online or offline).** User taps Report → phone needs a fix ≤ 2 min old inside the bbox (LOW-6 §5) →
phone builds a REPORT frame with its anonymous key, `ttl = category TTL`, inserts it into its own outbound queue
(BLE) **and**, when online, `POST /device/v1/frames` → server verifies, applies state, answers
`{"accepted":true,"msg_id"}` → desk shows it within one poll. Offline phones relay it over BLE (≤ 2 hops); when
any relaying phone is online it posts the same frame, so the desk still sees it.

**Vote.** Within 50 m of an active/escalated report the phone asks "Is this still valid?" once per report →
Yes/No becomes a VOTE frame (own report excluded, one vote per report) → posted the same way. At the category
threshold the desk (and every phone) renders it **Confirmed/escalated**.

**Resolve.** Desk taps Resolve → server signs a RESOLVE frame with the organizer key (`key_id` 1..8,
`ttl 21600`) → phones receive it over BLE and/or `/device/v1/reports/active` `frames[]` → dot disappears for
everyone, state `resolved`.

**Announcement.** Desk publishes → server signs a BCAST `0x01`/`0x02` → `GET /device/v1/announcements` and BLE
relay carry the same bytes → phones verify with `org_keys.json`, alert shows as a banner, stage update feeds the
stage widget (newest `created_at` per `stage` wins, SPEC §5.4).

**Heat.** Phone with "Share crowd data" ON posts signed uplinks (`/crowd`) and fetches `/device/v1/heatmap`;
zone levels come from the signed frame; a fresh desk override wins in the next snapshot.

**Degraded modes.** No network → everything above still works over BLE except desk visibility; server down →
`503 report_sync_unavailable`, clients keep queueing (backoff 30 s → 900 s, ≤ 50 items, exp. backoff
`min(900, 30·2^(n−1))`), BLE unaffected; no organizer key → phone can read, cannot resolve/publish.

---

## 12. Privacy invariants (non-negotiable)

1. **[FROZEN]** Reports carry **no free text, no photo, no name, no device model, no `user_id`** — only
   category, the reporter's own GPS fix, time and the anonymous key (LOW-6 §5).
2. **[FROZEN]** The anonymous reporting key is separate from `user_id`, the LOW-2 identity key `ik` and the
   location key `pk`; never displayed, never linked to a name (LOW-6 §5).
3. **[V0]** Device auth is an install token; no accounts, no e-mail, no password, no contacts, no address book.
4. **[FROZEN]** The desk never receives anything a phone would not broadcast to all phones: reports, votes,
   resolutions, announcements and the signed heatmap.
5. Desk annotations are organizer-only, bounded and purged with the report (§8.4); they never leave `/org/v1`.
6. No third-party analytics, no tracking pixels, no fingerprinting on desk or device routes.
7. **[FROZEN]** The uplink privacy rules still hold for the shared host: no IP+mailbox logs, zero PII on
   `/crowd`, blind mailbox (UPLINK-API §10).
8. Announcements are public by nature; the desk must never paste attendee data into them.

---

## 13. Implementation tasks and file ownership

| Task | Owner | Deliverable | Files (ownership) | Acceptance |
|---|---|---|---|---|
| `ca41bd00` **ORG-SPEC** | teodor-extra4 | this document | `docs/ops/ORGANIZER-PLATFORM.md`, `organizer-web/README.md`, `docs/ops/DEPLOY.md` | four agents can code without asking for the contract |
| `d2fa3447` **ORG-BACKEND** | (backend owner) | `/org/v1` + `/device/v1` service | `server/org/**` (new), reuse `server/heatmap/server.mjs` patterns, `core/reports/report.mjs` for validation | frame verification reuses core (no second parser); RESOLVE + announcement signing byte-identical to §6/§7; caps from §9 |
| `4bbac11d` **ORG-REPORTS-SYNC** | teodor-extra1 | LOW-6 §6 abstract interface → real provider | `server/org/**` (sync routes), `core/reports/**` untouched, client adapters behind existing flags | `POST /device/v1/frames` + `GET /device/v1/reports/active` match §5.1/§5.2 verbatim; idempotent by `msg_id`; restart-safe by re-post |
| `f27a7b4e` **ORG-WEB** | (web owner) | desk UI on `/org/v1` | `organizer-web/**` (replace `mock-service.js`, `createMockGateway()`) | screens §10 items 1–8 usable; composer enforces 200 B / stage schema; no direct BLE/gateway from the browser |
| `f0ff4363` **ORG-IOS** | (iOS owner) | device sync + organizer view | `ios/LinkUp/**` (sync client, announcements, report list), tests | posts/fetches §5.1/§5.2 with the same frame codec as BLE; no new key; sync stays off unless configured |
| `4971d189` **ORG-ANDROID** | (Android owner) | same on Android | `android/app/src/main/java/org/linkup/app/**` (+ `protocol/`) | same acceptance; **drop** `note`/`photo_b64`/`severity`/coarse-position (§5.5) |

Rules for the coders: **no wire changes** (any need for one is a `SPEC_CHANGE` on LOW-6/SPEC/HEAT, not a platform
edit); the server validates frames with `core/reports/report.mjs` and nothing else; clients reuse their existing
frame codec so a desk artifact and a BLE artifact are the same bytes.

---

## 14. NOT in v1

1. **No attendee accounts, sign-up, e-mail, phone number or social login** — devices hold an install token only.
2. **No free-text report notes and no report photos** — LOW-6 forbids them; they are not "coming later" in v1.
3. **No client-chosen severity, no 5-category enum, no 12-category enum** (§5.5, §8.2 — SUPERSEDED).
4. **No per-report chat, thread or reply-to-reporter** — there is no reporter identity to reply to.
5. **No push notifications** (APNs/FCM/WebPush). Announcements are pull + BLE relay.
6. **No SMS / e-mail / WhatsApp gateway.** The desk publishes frames, not messages.
7. **No map-tile proxy or satellite layer** — the desk renders the bundled vector fixture only.
8. **No analytics, dashboards-over-time, heat history, CSV/PDF export, or after-action reports.**
9. **No multi-venue administration** in one deployment (one venue per install; §15.3).
10. **No role hierarchy beyond read-only vs can-sign** (§15.2); no per-zone operator assignment.
11. **No editing or deleting a published announcement** — publish a new one; frames are immutable and signed.
12. **No deleting reports** — only resolve (signed) or let them expire (TTL / `no > yes + 1`).
13. **No device attestation** in v1 (App Attest / Play Integrity is an open human-lead decision).
14. **No cross-region replication, no HA, no database** — single origin, RAM-first, documented restart semantics.
15. **No over-the-air organizer key updates** (SPEC §7.2: keys come preloaded or from a scanned QR).
16. **No offline desk** (the prototype's local-storage mode is demo-only), no service worker caching of `/org/v1`.
17. **No third-party organizer/event API integration** (ticketing, BaaS, etc.).

---

## 15. Open questions

Blocking = an agent cannot finish without an answer; the pinned default applies until then.

| # | Question | Default pinned for v1 | Blocking? |
|---:|---|---|---|
| 15.1 | `CONTRACT v0` text itself (never reached the ORG-SPEC dispatch) | reconstruct from LOW-6/SPEC/uplink + client WIP (§0) | no — defaults are stated |
| 15.2 | Desk auth mechanism, roles, CORS allow-list, login rate limit, session lifetime | single shared desk secret → HttpOnly session cookie, 10 attempts/15 min/IP, 12 h idle / 7 d absolute, same-origin only, read-only vs can-sign | **yes** (ORG-BACKEND starts here) |
| 15.3 | `Venue` fields | one venue per deployment: `{venue_id, name, bbox, zone_count, timezone}` | no |
| 15.4 | Storage model (v0 says "storage") | RAM for frames/state, one JSON file for announcements + annotations, no DB | no |
| 15.5 | `announcements` device/desk response shape, default `ttl_sec`, retention | §5.3 shape, `ttl 1800`, 200 records / `created_at+ttl+300` | no |
| 15.6 | Desk annotation shape/retention (organizer-only field) | ≤280 chars, RAM + file, purged with the report | no |
| 15.7 | Category count 10 (LOW-6) vs 12 (dispatch) | **10, codes 0..9** (§8.2) | **yes** — raised (NEED msg 7305) |
| 15.8 | Does the desk sign announcements server-side (organizer seed in env) or upload pre-signed frames? | server-side signing with `key_id` from env, so the browser never holds a key | **yes** (ORG-BACKEND) |
| 15.9 | Device sync namespace: v0 `/device/v1/*` vs LOW-6 §6 `/v1/frames` | `/device/v1/frames` + `/device/v1/reports/active` (§5.1/§5.2) | no |
| 15.10 | Does the desk need the heat proxy at all, or read `/heatmap` directly? | proxy `/org/v1/heat` for same-origin simplicity | no |
| 15.11 | Attestation before public exposure | out of v1; keep the aggregator non-public until decided | no |
| 15.12 | Announcement audience scoping (all zones vs zone subset) | all devices (BROADCAST_ID); zone scoping would be a wire change | no |

---

## 16. References

- **LOW-6** (reports/votes/resolve, categories, thresholds, TTLs, anti-abuse, sync interface):
  `docs/spec/LOW-6.md` §2–§6; `core/reports/report.mjs`; vectors `core/reports/traces/report_vectors.json`;
  `node --test core/reports/report.test.mjs`.
- **BLE-SPEC** (frames, BCAST payloads, announcement alerts/stage JSON, Ed25519 preimage, key table):
  `docs/SPEC.md` §5.1–§5.4, §6.1, §7.1–§7.2, §8.2 (organizer QR), §9 (worked hex).
- **HEAT / uplink** (heatmap frames, zone override, hosted host, TTLs, privacy): `docs/spec/HEAT.md` §2/§4/§6,
  `docs/ops/UPLINK-API.md` v1.1, `server/heatmap/server.mjs`, `core/heatmap/heatmap.mjs`.
- **Deployment**: `docs/ops/DEPLOY.md`, `deploy/uplink/RUNBOOK.md`, `deploy/uplink/linkup-uplink.conf`.
- **Prototype (visual baseline, not the service)**: `organizer-web/` (`index.html` sections 01–03, `domain.js`,
  `mock-service.js`).
- Tasks: `ca41bd00` (this spec), `d2fa3447`, `f27a7b4e`, `f0ff4363`, `4971d189`, `4bbac11d`, `20231198` /
  `02a258ce` / `1837bea6` / `b5f734cf` (LOW-6 lineage), `ac613561` (uplink contract).

## Changelog

- **2026-12-13 — v1.** First version. Reports/votes/resolve adopted from LOW-6 (10 categories 0..9, thresholds
  3/10/25, per-category TTL, `no > yes + 1` expiry, 3 reports/600 s, 1 vote/report); the 5-category enum from
  CONTRACT v0 and the `note`/`photo`/`severity`/coarse-position DTO marked SUPERSEDED; announcements frozen to
  BCAST `0x01`/`0x02` with the SPEC §7.1 preimage (worked example verified against SPEC §7.2 `src_id`);
  `/device/v1` = LOW-6 §6 sync under the v0 namespace; `/org/v1` desk surface pinned with v0 routes and open
  shapes; heat delegated to UPLINK-API v1.1; desk screens inventoried; task table with ownership; explicit
  NOT-in-v1 list; open questions separated from the frozen text.
