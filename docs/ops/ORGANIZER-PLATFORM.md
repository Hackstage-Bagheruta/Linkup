# LinkUp Organizer Platform — spec v1.4

Task: **`ca41bd00` ORG-SPEC** (this document). Sibling tasks: `d2fa3447` ORG-BACKEND, `f27a7b4e` ORG-WEB,
`f0ff4363` ORG-IOS, `4971d189` ORG-ANDROID, `4bbac11d` ORG-REPORTS-SYNC.
Branch: `docs/organizer-platform-spec`. Status: **v1.4 — implementation contract for four agents.**

> **v1.1 supersedes the route surface of v1 (`e806092`) and is now the single source of truth.** The lead's
> **frozen route list** (bus #7468) wins over the routes v1 had recovered from `CONTRACT v0`. §5 and §6 carry
> **exactly** that list and nothing else; there is no `/org/v1/login`, no `/org/v1/logout`, no
> `/org/v1/whoami`, no `/org/v1/heat/{zone}`, no `/reports/{id}/resolve`, no `/reports/{id}/annotation` and no
> `/device/v1/heatmap`. Every correction, and why, is itemised in
> [Changes since `e806092`](#changes-since-e806092) so a reviewer reads the delta rather than the whole document.
> **v1.2 adds one clarification and nothing else:** `status` (organizer workflow, writable) and `state` (LOW-6
> lifecycle, read-only) are **different fields and both are correct** — `GET /org/v1/reports` returns both and the
> desk shows both (§6.3). No route, DTO elsewhere, or wire byte changed.
> **v1.4 syncs the document to the backend that now exists (`feat/org-backend` @ `ba73a3d`) and adds no route,
> DTO or wire byte:** §4 carries the **closed** frame-decode vocabulary (`FRAME_DECODE_REASONS`: `signature`,
> `src_id`, `out_of_bounds`, … — the doc-only `bad_*` spellings are gone) with one 400 path and
> `frame_hex_invalid` reserved for non-lowercase-hex / wrong length; §6 documents the two **facilities**
> (`GET /org/v1/health`, `POST /org/v1/users`) and the rule behind them (**a duplicate route is a defect, an
> operational route is a facility**); §6.3 adds the **desk lifecycle rendering** rule (`state` with a
> `state`-or-`status` fallback, own presentation for `escalated` and `expired`, Escalated counter from
> `counts.escalated`); §6.3.2 and §15.15-15.16 are now settled rather than pending, and the enroll section is
> reconciled with the server that implements it.
> **v1.3 pinned two spellings that were only implied, and adds no route, DTO or wire byte:** what `PATCH
> /org/v1/reports/{id}` accepts (§6.3.1 — exactly `{"status":"resolved"}` or `{"status":"dismissed"}`; anything
> else, `"ack"` included, is `400 invalid_status`) and the exact enroll preimage bytes (§5.0 — domain
> `linkup-org-enroll-v1`, `‖ ts(u32 BE) ‖ pubkey(32)`, 56 B, `ts` within ±300 s). Both were guessed wrong by a
> harness that had only this document, so both are now spelled out rather than left to inference.
> LOW-6 semantics, retention, storage, the auth model and the do-not-log rule are carried forward — and where v1
> had pinned a *different value* for one of those, it is corrected to the value the ruling states, listed in the
> same delta section.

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
| **[SUPERSEDED]** | Contradicted by a merged spec **or** by the lead's frozen route list. Do **not** implement. |
| **[RULED]** | Fixed by the lead's frozen route list (bus #7468) and the ruling that it wins over `CONTRACT v0`. |

Recovery sources for **[V0]**: `~/.cache/wt-org-android/android/app/src/main/java/org/linkup/app/protocol/OrgReport.kt`
(task `4971d189`, cites "CONTRACT v0": `/device/v1/*` paths, bearer install token), plus the lead's correction
message in task `ca41bd00` (auth, `/org/v1` vs `/device/v1`, announcements, heat proxy, venues, errors, storage,
privacy, deployment = human step). Open items are collected in §15 and were raised with the lead on the bus
(`[task:ca41bd00] NEED`, msg 7305) before this document was frozen.

**Where the route list comes from now (v1.1).** The lead's frozen list in bus #7468 is the authority for every
path in this platform, and the lead ruled that it beats v1's recovered `CONTRACT v0` routes. So the two tables in
§5 and §6 are **[RULED]**, not **[V0]**: a path that is not in them does not exist, a path that is in them is
spelled exactly as written. Routes are the *only* thing the ruling changed wholesale; `CONTRACT v0`'s request-body
details survived only where the ruling explicitly restated them (`{secret}` for login, `{kind, text, audience,
priority}` for announcements, `{status}` for resolve, `{zones:[…]}` for heat), and are **[SUPERSEDED]** everywhere
else (`{user, pass}`, `{action}`, bare `{kind, text}`, `note`/`photo`/`severity`, `title`/`body`).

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
| Report **`state`** (lifecycle) | `active` · `escalated` · `resolved` · `expired` — derived from the vote counts and the category TTL | **LOW-6** §4.4 — read-only, written by the network |
| Report **`status`** (workflow) | **on the wire `resolved` · `dismissed` only** — did a human close this report; `new` / `acknowledged` are desk presentation only and are never sent | this doc §6.3, §6.3.1 — the **only** field `PATCH /org/v1/reports/{id}` writes |
| Vote | `(report_id, voter anon key)` — first vote wins | **LOW-6** §4.2 |
| Resolution | `report_id`, signed by organizer `key_id` 1..8 | **LOW-6** §2.2/§2.3 |
| Organizer key | `key_id` `1..8` | SPEC §7.2 (`org_keys.json`, max 8 keys) |

**Reports are LOW-6, not a new invention.** `core/reports/report.mjs` is the reference implementation and the
only definition of the REPORT/VOTE/RESOLVE payloads; `docs/spec/LOW-6.md` is the source of truth (§8).

---

## 3. Roles, auth, key model

| Actor | Credential | What it may do | Notes |
|---|---|---|---|
| **Attendee device** | bearer **install token** = the install's anonymous Ed25519 **public key, 64 lowercase hex** (the token *is* the pubkey; no separate secret is issued) **[RULED]** | `POST /device/v1/enroll` (once per install), `POST /device/v1/frames`, `GET /device/v1/reports/active?since=`, `GET /device/v1/announcements?since=` | No accounts, no cookies, no registration form, no opaque token and no token expiry: possession of the key is proved by the enroll signature (§5.1) and every later call is `Authorization: Bearer <64 hex>`. The key is the LOW-6 anonymous reporting key (`AnonymousReportKey`, LOW-6 §5), which is already the HEAT `install_pubkey`: one install identity, no new secret. |
| **Organizer (phone)** | unlocked organizer key in the device's key table (`key_id` 1..8, SPEC §7.2 + QR import §8.2) | sees the report list/map, taps Resolve (emits a real `RESOLVE` BCAST), publishes announcements over BLE | LOW-6 §5 last bullet. Works offline; no desk account needed. |
| **Desk session** | `POST /org/v1/session` with body `{"secret":"<desk password>"}` → session token, sent back as `Authorization: Bearer <token>` **[RULED route + body]**; users are stored with **scrypt** password hashes and a **role** of `organizer` or `lead` **[RULED]** | everything under `/org/v1` | **There is no `/org/v1/whoami`**: the session identity (username, role, signer `key_id`) is returned by `POST /org/v1/session` and by nothing else, so the desk must cache it from login. `DELETE /org/v1/session` ends it. Server-side secrets never enter the repo; login is rate-limited; no third-party IdP in v1. |
| **Desk → signed artifacts** | the **organizer signing key** (`key_id` 1..8, Ed25519 seed in the env file) | signs announcements and RESOLVE frames on behalf of the desk | Same key table phones trust. A desk that cannot sign can only *read*. |
| **Service → heat** | `HEAT_ORGANIZER_TOKEN` bearer (UPLINK-API §8) | `POST /organizer` zone override | Constant-time compare; endpoint answers `403 organizer_disabled` when unset. |

Rules:

1. **[FROZEN]** Every artifact a phone accepts is signed and verified exactly as SPEC §7.1 / LOW-6 §2.3.
   The desk never sends an unsigned "trust me" instruction.
2. **[FROZEN]** `key_id 1..8` only; `key_id 0` is self-signed (REPORT/VOTE) and is rejected for
   announcements, RESOLVE and HEATMAP.
3. **[RULED]** Device auth is a bearer install token (the pubkey hex, §5.1); **there is no device account, no
   password, no e-mail, no token store**. Desk users are two roles only — `organizer` and `lead` — with scrypt
   password hashes and opaque session bearers.
4. **[RULED]** Role granularity is exactly `organizer | lead`; both may resolve reports and publish
   announcements, and `lead` additionally manages desk users. Anything finer is out of v1 (§14.10).
5. Secrets (`HEAT_SIGNING_SEED_HEX`, organizer seed, `HEAT_ORGANIZER_TOKEN`, desk session/users secret) live in
   `/etc/linkup-uplink/uplink.env` (`root:root 0600`), never in the repo (UPLINK-API §9.1, RUNBOOK §4.2).

---

## 4. Shared transport, errors, storage

**[FROZEN]** inherited from UPLINK-API v1.1 §3 and reused unchanged:

| Rule | Value |
|---|---|
| Scheme | HTTPS only, JSON bodies, `cache-control: no-store`, `x-content-type-options: nosniff`. **One exception [RULED]:** `GET /org/v1/keys` serves public key material with `cache-control: public, max-age=300, must-revalidate` + an `ETag` (§6.4) — per-session and per-install payloads stay `no-store`. |
| Error envelope | `{"error":"<lowercase snake_case>"}` with an HTTP status; never HTML, never nested |
| Body caps | **4096 B** generic, **2048 B** for `/loc/{mailbox}`; over the cap → `413 {"error":"body_too_large"}` |
| Bad JSON | `400 {"error":"invalid_json"}`; empty body → `400 {"error":"empty_body"}` |
| Unknown path | `404 {"error":"not_found"}`; wrong method on a real path → `405 {"error":"method_not_allowed"}` + `Allow` |
| Internal failure | `500 {"error":"internal"}` (no stack traces) |
| CORS | reference server emits `*`; `/org/v1` is **same-origin only** (the desk is served from the same host), so no wildcard on the desk surface |

**The error set is closed [RULED]:** `400`, `401`, `403`, `404`, `405` (always with an `Allow` header),
`409`, `413`, `429`, `500`. Any other status is a defect. Codes outside this list and outside LOW-6's decode
reasons (`503 report_sync_unavailable` in v1) are gone: an unconfigured backend is an operator error, not a
client-visible state.

| Status | `error` | Cause |
|---|---|---|
| `400` | `<the decoder's own word>` | reported verbatim from the frame validator. The vocabulary is **closed and frozen** as `FRAME_DECODE_REASONS` (`server/org/reports.mjs:53-69`), restated from `core/reports` `decodeFrame` and pinned by `fixtures/reports/report_vectors.json`: `category` · `dst_id` · `key_id` · `length`¹ · `not_bcast` · `out_of_bounds` · `payload_len` · `payload_version` · `signature` · `src_id` · `src_id_reserved` · `ttl` · `unknown_key` · `unknown_kind` · `vote_value`. These are the validator's strings, not ours to rename |
| `400` | `frame_hex_invalid` | **reserved for exactly two cases [RULED]:** `frame` is not lowercase hex at all, or it is not a frame of the right length. Nothing else may produce this code — a malformed frame is a `400`, never a `409` and never a silent accept |
| `400` | `invalid_json` · `empty_body` · `body_too_large`→`413` | transport-level rejections (§3 UPLINK-API) |
| `400` | `unknown_field:<name>` | a field the frozen body does not define (e.g. `title`, `severity`, `photo_b64`) |
| `401` | `unauthorized` | missing/expired desk session, or a device bearer that is not a 64-hex install pubkey |
| `403` | `forbidden` · `not_signer` | role `organizer` doing a `lead` action · desk tried to sign with a key it does not hold |
| `404` | `not_found` | no such route, no such `report_id`/`poi_id` |
| `405` | `method_not_allowed` | wrong method on a real path; **must** carry `Allow: <methods>, OPTIONS` |
| `409` | `conflict` | a state transition that cannot apply (e.g. patching a report that is already `resolved`). A repeated REPORT/VOTE frame is **idempotent, never `409`** (§5.2) |
| `413` | `body_too_large` | over the 4096 B generic cap |
| `429` | `rate_limited` | LOW-6 §4 limits (3 REPORTs / 600 s / device), or an edge limit |
| `500` | `internal` | unhandled failure; no stack trace, no request body in the response |

**The frame-rejection path is single [RULED, ruling D3].** Every rejected frame leaves through one function,
`sendFrameRejection` (`server/org/server.mjs:423-426`): the decoder's own word when it is in the closed set, and
`frame_hex_invalid` otherwise (`frameRejectionCode`, `server/org/reports.mjs:79-83`) — an unrecognised reason
degrades to `frame_hex_invalid` rather than inventing a new public code, because the error set above is closed.
When the emitted code differs from the raw verdict the body carries both, `{"error":"frame_hex_invalid",
"reason":"length"}`, so nothing is lost. The `bad_*` / `outside_bounds` spellings that earlier versions of this
document carried (`bad_signature`, `bad_src_id`, `outside_bounds`, `bad_payload_len`, `bad_ttl`, `bad_version`,
`bad_kind`) were **doc-only** and are gone: `signature`, `src_id`, `out_of_bounds`, `payload_len`, `ttl`,
`payload_version`, `unknown_kind` are the wire. One near-collision to keep straight: `401 bad_signature` on
`/device/v1/enroll` (§5.0) is a **different code for a different failure** — the enroll signature did not verify —
and it stays; the closed decode vocabulary above governs **frames** only. ¹ `length` is in the constant but never surfaces as its own code —
`isFrameHexInvalidReason` (`server/org/reports.mjs:72`) maps it to `frame_hex_invalid`, and so does `frame_hex`.
Two `400`s on `/device/v1/frames` are **not** decoder verdicts and keep their own words: `future_timestamp` and
`expired`, from the LOW-6 §6.1 time window (`frameTimeError`, `server.mjs:972-978`).

**Storage [RULED — §15.4]:** one SQLite database in **WAL** mode at `/var/lib/linkup-org/org.db`.

- Tables: `devices`, `device_tokens`, `org_users`, `org_tokens`, `reports`, `votes`, `announcements`, `pois`,
  `org_keys`, `audit` — created on first start (`node:sqlite`, zero npm dependencies, `PRAGMA journal_mode = WAL`,
  `PRAGMA busy_timeout = 5000`, `PRAGMA foreign_keys = ON`).
- The path is deployment configuration (`ORG_DB_PATH`), **not** a repository path; the dev default
  `.org-data/org.db` is a scratch database, and tests use `':memory:'` (which skips WAL — an in-memory DB needs
  no journal).
- **Retention [RULED]: reports 7 days, audit 30 days.** A report row disappears after its own LOW-6 TTL
  (§8.2) *and* no later than 7 days; the `audit` table (organizer actions: who resolved/published/patched what,
  and when) is pruned at 30 days.
- **No PII store exists.** There is no free-text column anywhere in the schema, no photo column, and no
  attendee identity beyond the anonymous per-install key (LOW-6 §5). `org_keys` holds organizer **public** keys
  only (`key_id`, `pk_hex`, `src_id`, `created_ts`, `status`): there is no seed column and no private key column,
  and the response edge refuses a secret-shaped field (§6.4).
- **Do-not-log rule [RULED]:** the service never writes a client IP or port to a log file, and never emits a log
  line that pairs an IP with a report id, an install key, a session or a mailbox. Access logging is off for
  `/org/v1` and `/device/v1` at the vhost (`deploy/uplink/linkup-uplink.conf`: `access_log off` on the mailbox
  and sync locations). Only counts and error reasons may be logged. This is the same rule that keeps UPLINK-API's
  mailbox blind (§12.7, UPLINK-API §10).

---

## 5. Device API — `/device/v1` **[RULED: four routes, nothing else; bodies FROZEN by LOW-6 §6]**

Phone endpoints. Sync is **off** in the shipped builds (no base URL) until the client change lands; this section
is what those clients implement.

**The complete device surface [RULED]:** `POST /device/v1/enroll`, `POST /device/v1/frames`,
`GET /device/v1/reports/active?since=`, `GET /device/v1/announcements?since=`. Anything else — in particular
`/device/v1/heatmap` and `POST /device/v1/reports` — does not exist and must not be called.

### 5.0 `POST /device/v1/enroll` — register the install key **[RULED — exact preimage bytes]**

Once per install, before the first frame post. It proves the device holds the private key for the install pubkey.

```json
{"install_pubkey":"<64 lowercase hex>","ts":1797100000,"sig":"<128 lowercase hex>"}
```

| Field | Rule |
|---|---|
| `install_pubkey` | 64 lowercase hex — the raw 32-byte Ed25519 public key. Not 33 bytes, not base64, not upper-case hex |
| `ts` | unix seconds, **integer**. Window: **`abs(ts − server_now) ≤ 300` s** (`enrollSkewSec`). Outside the window → `400 {"error":"ts_out_of_range"}` |
| `sig` | 128 lowercase hex — the 64-byte Ed25519 signature over the preimage below |

- **Signed bytes [RULED — exact, fixed field order]: `"linkup-org-enroll-v1" ‖ ts ‖ pubkey(32)` — 56 bytes.**
  20-byte ASCII domain `linkup-org-enroll-v1`, then `ts` as **uint32 big-endian** (4 bytes), then the raw 32-byte
  public key: `20 + 4 + 32 = 56`. Ed25519 pure (§7 rules: RFC 8032, no prehash, no context). The pubkey goes in
  as **bytes**, the domain as **ASCII**, the timestamp as **4 big-endian bytes** — never as hex text, never as a
  decimal string. JSON key order is irrelevant; only the preimage byte order above is frozen.
- **Length rule:** the preimage is **exactly 56 bytes** and the domain string is **exactly 20 bytes**
  (`linkup-org-enroll-v1`). A 55-byte preimage is a different preimage, not a variant of this one.
- **`ts` is validated before the signature.** A **non-integer** `ts` or a `ts` outside ±300 s is
  `400 {"error":"ts_out_of_range"}` even when the signature would have matched some other preimage — a client that
  sends a `ts` next to a wrong preimage reads `ts_out_of_range`, not `bad_signature`, which is the signature of a
  domain mismatch: read it as "your preimage is wrong", not as a clock problem. A body with **no** `ts` at all
  skips the window and is verified against the 55-byte legacy preimage instead (§ "Enroll shapes" below).
- Errors, in the order the server applies them: `400 invalid_install_pubkey` (not 64 hex) → `400 ts_out_of_range`
  (non-integer or shifted `ts`) → `400 invalid_signature` (not 128 hex) → `429 rate_limited` (10 enroll attempts /
  3600 s per pubkey) → `401 bad_signature` (verification failed). A harness can import the reference preimage
  builders instead of re-deriving them: `enrollTimedSignedBytes(ts, pubkeyHex)` for the 56-byte form and
  `enrollContractSignedBytes(pubkeyHex)` for the 55-byte one (`server/org/server.mjs:156`, `:168`).

**Enroll shapes: contract vs server, as of `feat/org-backend` @ `ba73a3d` [settled — no guessing left].**

| | Contract (this document) | Server `ba73a3d` |
|---|---|---|
| Preimage | `"linkup-org-enroll-v1" ‖ ts(u32 BE) ‖ pubkey(32)` = **56 B** | **same, verified first** — `enrollTimedSignedBytes` (`server.mjs:156`), verified at `:919` |
| `ts` in the body | required, ±300 s (`enrollSkewSec`) | required when present, ±300 s, checked **before** the signature (`:889-903`) |
| Legacy 55 B preimage | not the contract | **accepted when no `ts` is sent** — `enrollContractSignedBytes` (`:168`), verified as the fallback (`:920`) |
| Success body | `201 {"enrolled":true,"install_pubkey"}` | `201 {"enrolled":true,"install_pubkey","device_token","token_kind":"install_pubkey"}` — deliberately **no** `token` key (`:944-950`) |
| Bearer afterwards | the pubkey hex | the pubkey hex (`authDevice` `:397-405`); tokens minted by older builds (`device_tokens`) are still honoured (`:406`) |

- **Both preimages verify, in a fixed order:** the RULED 56-byte form first, the 55-byte contract form second and
  only when the body carries no `ts` (`:917-921`). So the 55-byte form that
  `ios/LinkUp/Services/OrganizerDeviceAPI.swift:93` builds (`enrollProofPrefix = "linkup-device-enroll-v1"`) now
  **works** — it was rejected with `400 ts_out_of_range` before that fallback existed, which is the failure the
  platform rehearsal recorded (F-1 / SEED-1, `docs/ops/PLATFORM-REHEARSAL.md` on `test/platform-e2e` @ `5cc3a48`).
  New clients still send the 56-byte form: the fallback is a rollout bridge, not a second contract.
- **The response is the contract's, not an opaque token's:** `{enrolled, install_pubkey}` plus
  `device_token` (the same pubkey under the historical key name) and `token_kind`, and explicitly no `token` — a
  `token` in that 201 means "the server minted a credential", which is the defect the ruling removed. The bearer
  is the pubkey hex, nothing expires, and a phone never persists a server-issued secret.
- `docs/ops/UPLINK-API.md` (v1.1, this branch) defines **no enroll preimage at all** (`grep -c enroll` = 0), so the
  only two texts are this section and the iOS constant named above.
- A harness never has to guess: sign the 56-byte preimage, send `ts`, expect `{enrolled, install_pubkey,
  device_token, token_kind}` and use the pubkey hex as the bearer.

- The domain string keeps enroll **domain-separated** from every other signature in the product: LOW-6 frames sign
  `header || payload` with no ASCII domain, and the HEAT uplink signs `"linkup-heat-up-v1" || …` (HEAT §3.2). An
  enroll signature therefore can never be replayed as a frame or as a crowd uplink.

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
- `status` ∈ `active | escalated | expired | resolved` (LOW-6 §4.4). **On this device route `status` is the
  LOW-6 *lifecycle* and the name is frozen wire — do not rename it.** The desk surface (`GET /org/v1/reports`)
  exposes that same value as `state` and keeps `status` for the organizer workflow (§6.3), so the two names are
  deliberate, not a copy-paste error.
- `frames` are the signed frames the server holds: the client **verifies and applies them exactly as if they
  arrived over BLE**, then may relay them. This is the convergence mechanism; counts become exact
  (`yes`/`no`) instead of the "~N" approximate BLE counts.
- `since` filters by `created_at`; a client that has been offline passes its last seen timestamp.

### 5.3 `GET /device/v1/announcements?since=<unix>` — fetch announcements **[RULED path; honours `?since=`]**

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

### 5.4 No `/device/v1/heatmap` **[RULED — removed]**

v1 proposed a device-side heat proxy; the frozen list has no such route. Phones get the heatmap from the
**uplink** surface instead: `GET https://linkup.zuik.us.to/heatmap`, envelope `version, snapshot_at, ttl_sec,
reemit_sec, zone_count, frame_hex, frame_b64` (UPLINK-API §5, HEAT §6), verified with `org_keys.json` and the same
decoder as BLE. The platform neither proxies nor re-signs it — `/org/v1/heat` (§6) is the desk's view of the same
data.

### 5.5 `POST /device/v1/reports` — **[SUPERSEDED]**

The `/device/v1/reports` DTO in `OrgReport.kt` (fields `note`, `photo_b64`, `severity`, `coarse_lat`/`coarse_lon`,
`zone_id`) predates the LOW-6 correction. It is **not** part of v1: LOW-6 §5 forbids free text and personal data,
the REPORT frame carries the phone's GPS fix at 1e-6 inside the festival bbox, and urgency comes from the
category's vote threshold, not from a client-chosen severity. Use `POST /device/v1/frames` (§5.1).

---

## 6. Desk API — `/org/v1` **[RULED: nine contract routes + two facilities, nothing else]**

Browser-facing. Every route except `POST /org/v1/session` and the two facilities below (`GET /org/v1/health` is
unauthenticated, `POST /org/v1/users` needs a `lead` session) requires a desk session bearer (§3) and returns the
closed error envelope (§4). Nothing here is reachable from a device token; nothing under `/device/v1` is
reachable from a desk session.

**The frozen list — these nine contract routes, and nothing else [RULED]:**

| # | Method | Path | Purpose | Body / query | Response |
|---:|---|---|---|---|---|
| 1 | `POST` | `/org/v1/session` | log in, create session | `{"secret":"<desk password>"}` | `201 {"token","expires_at","username","role","key_id"}` — **the only place the session identity is returned** |
| 2 | `DELETE` | `/org/v1/session` | log out | — | `204` |
| 3 | `GET` | `/org/v1/reports` | desk feed | `?status=&category=&since=` (`?status=` filters the **workflow** field) | `200 {"reports":[…]}` — every item carries **both** `state` (LOW-6 lifecycle, read-only) and `status` (organizer workflow) plus §5.2 fields + `resolved_at`/`resolved_by` (§6.3) |
| 4 | `PATCH` | `/org/v1/reports/{id}` | organizer workflow: **resolve** or **dismiss** only (resolve signs a RESOLVE frame) | `{"status":"resolved"\|"dismissed"}` — **the only two accepted values; anything else, `"ack"` included, is `400 {"error":"invalid_status"}`** (§6.3.1) | `200 {"report_id","id","status","action","resolved_at","resolution_status","resolution_frame_hex","resolution_kind","emitted"}` — **writes `status` only, never `state`** (§6.3) |
| 5 | `GET` | `/org/v1/announcements` | published history | `?since=` | `200 {"announcements":[…]}` (§6.2) |
| 6 | `POST` | `/org/v1/announcements` | publish a signed announcement | `{"kind","text","audience","priority"}` (§6.1) | `201 {"id","msg_id","kind","created_at","ttl_sec","frame_hex","audience","priority"}` |
| 7 | `GET` | `/org/v1/heat` | current heat, desk view | — | `200 {"zones":[{"zone_id","name","level","updated_at","source"},…]}` |
| 8 | `GET` | `/org/v1/venues` | venues of this deployment | — | `200 {"venues":[{"venue_id","name","bbox","zone_count","timezone"}]}` |
| 9 | `PATCH` | `/org/v1/pois/{id}` | update a point of interest | `{"status":"open"\|"busy"\|"closed"\|"moved"}` | `200 {"id","status","updated_at"}` |

**Facilities, not contract routes [RULED].** Three routes are served on purpose and are **not** part of the nine:
`GET /org/v1/health` (the deploy gate's smoke line — `{"ok":true,"service":"linkup-org","api_version":1,…}`,
`server.mjs:431`), `POST /org/v1/users` (create/upsert a desk user, `lead` only — this is how the **first lead
account** gets created before any session exists, `server.mjs:509`) and `GET /org/v1/keys` (the organizer
**public** key ring a phone needs to verify a desk frame, §6.4 — unauthenticated and cacheable, because public key
material is not a credential). They are facilities: the desk UI does not call them, and they are not in the frozen
nine. `/org/v1/keys` is the one facility a **client** does call, and its shape is pinned in §6.4 because two app
teams implement against it.

**The rule, in one sentence: a duplicate route is a defect, an operational route is a facility.** The four routes
removed in `eeea60d` (D4) — `POST /org/v1/login`, `POST /org/v1/logout`, `GET /org/v1/whoami`,
`GET /org/v1/heatmap` — were **duplicates** of canonical behaviour (`/session` POST and DELETE, the session
response, `/heat`): same data, second spelling, so they had to die. `/health` and `/users` answer questions no
other route answers (is the process up? bootstrap the first account), which is why they stay. A route that only
re-spells an existing one is a defect even if it works; a route that serves an operation the contract does not
otherwise cover is a facility, documented here and outside the count.

**Deliberately absent [SUPERSEDED]** — a client that calls any of these is broken:

- `POST /org/v1/login` and `POST /org/v1/logout` → use `POST` / `DELETE /org/v1/session`.
- `POST /org/v1/reports/{id}/resolve` → use `PATCH /org/v1/reports/{id}` with `{"status":"resolved"}`.
- `POST /org/v1/reports/{id}/annotation` → there is no annotation route in the frozen list (§8.4).
- `POST /org/v1/heat/{zone_id}` → the desk **reads** `/org/v1/heat`; a zone override is the uplink's
  `POST /organizer` (UPLINK-API §6.4), and POI status is `PATCH /org/v1/pois/{id}`.
- `GET /org/v1/whoami` → the session identity comes from `POST /org/v1/session` and from nothing else (§3).
- `GET /org/v1/heatmap` (the route is `/org/v1/heat`), any `{"action":…}` request body. `/health` and
  `/users` are **not** absent — they are the two facilities documented above, and `GET|POST /org/v1/users` is
  wrong on the method: the route is `POST` only, `lead` only.

### 6.3 `status` and `state` are two different fields — both are correct **[RULED]**

A report on the desk carries **two independent fields**. They were being read as one conflict; they are not:
`status` is the **organizer workflow**, `state` is the **LOW-6 lifecycle coming off the network**.

| Field | Values | Written by | Source of truth | Mutable by the desk? |
|---|---|---|---|---|
| `state` | `active` · `escalated` · `resolved` · `expired` | the **network** (the frames) | LOW-6 §4.4 — derived from the vote counts and the category TTL | **No. Read-only.** A phone can escalate or expire a report with no desk action at all |
| `status` | the workflow vocabulary is `new` · `ack` · `resolved` · `dismissed` (`WORKFLOW_STATUSES`, `server/org/reports.mjs:172`), but **only `resolved` and `dismissed` are settable** (§6.3.1). `new` is the server's derived default while the desk has not acted (`workflowStatusOf`, `:178-185`); `ack` exists in the vocabulary yet **no route writes it** — it is desk presentation only | the **desk** | organizer workflow — has a human resolved or dismissed this report | **Yes**, via `PATCH /org/v1/reports/{id}` — and it is the **only** thing a PATCH changes |

Rules:

1. `GET /org/v1/reports` returns **both** fields on every item: `{"id", "state", "status", …}`.
2. `PATCH /org/v1/reports/{id}` writes `status` and answers `{"id","status","frame_hex"?}`. It never writes,
   derives or overrides `state`; `state` is recomputed from LOW-6 on every read.
3. The two move independently, and the mixed combinations are legitimate: `state:"escalated"` with
   `status:"new"` (the crowd confirmed it, nobody has closed it yet) or `status:"dismissed"` with
   `state:"expired"` (the organizer closed a report whose TTL had already run out). Neither is an error state.
4. **`PATCH {"status":"resolved"}` is not the same event as `state:"resolved"`.** The first is the organizer's
   decision, and it is what emits the signed RESOLVE frame; the second is the LOW-6 lifecycle value, which also
   becomes `resolved` once that frame is applied by the phones and the server. They agree afterwards; they are not
   the same field, and the desk must never write `state`. **Rendering rule: resolution is shown only after the
   signed RESOLVE frame arrives and verifies** — never from the PATCH's HTTPS `200` alone, and never from
   `resolution_status` alone. A `200` without the frame (or with `emitted:false` and no
   `resolution_frame_hex`) leaves the card open.
5. **The desk shows both.** A card carries the workflow chip (`New` / `Acknowledged` / `Resolved` / `Dismissed`),
   which is `status` — with `Acknowledged` presentation-only, since no route sets `ack` (§6.3.1)
   **and** the lifecycle badge (`Escalated · confirmed` / `Expired` / `Active`), with distinct labels. Rendering
   only one of them is exactly the bug this section exists to prevent — and a reviewer who sees only one state
   word on a card should treat it as a defect, not as a wording preference.
6. `?status=` on `GET /org/v1/reports` filters the **workflow** field. The frozen list has no `?state=` query
   parameter, but the server also accepts **`?state=`** (lifecycle) as an additive filter
   (`server.mjs:546-556`) — a desk may use it, and a client must not require it: filtering `state` client-side
   stays correct.

**Desk lifecycle rendering [RULED].** The lifecycle badge is rendered from the row's `state`, never inferred
from `status` and never tallied from a mix of both: `escalated` and `expired` each get their **own** presentation
("Escalated · confirmed" and "Expired" are different badges with different copy), and neither may be normalised to
"New" or folded into a resolved/total figure. Read `state` with a **`state`-or-`status` fallback** for servers that
pre-date the split (if `state` is absent the row's `status` still carries the lifecycle — §6.3.2), so one build of
the desk works against both. The **Escalated counter comes from `counts.escalated`** in the feed envelope, which
the server computes over `state`; the desk never recomputes its own tally from the page of rows it happens to hold,
because a filtered or paginated page would silently under-count.

Details frozen regardless of the shape of a row:

- **#4 Resolve/Dismiss** MUST emit a real LOW-6 RESOLVE frame when it moves a report to `resolved`: payload 11 B
  (`key_id` 1..8, `kind 0x05`, `ver 0x01`, `report_id`), header `ttl_sec 21600`,
  `src_id = SHA-256(org_pk)[0..8]`, `dst_id = BROADCAST_ID`, trailing 64 B Ed25519 signature over the SPEC §7.1
  preimage. It reaches phones over BLE *and* through `GET /device/v1/reports/active` (`frames[]`). Patching is
  idempotent per `report_id`: re-patching the same status emits no second frame and is **not** a `409`.
- **#6 Announcements** MUST produce a signed BCAST `0x01`/`0x02` frame (§7). The desk never "sends text": it
  signs a frame, and the response carries `frame_hex` so the desk can show exactly what went out.
- **#7 Heat** is read-only for the desk: `{"zones":[…]}` carrying the level the signed frame carries (a fresh
  organizer override wins for `now − updated_at < 900` s with `updated_at ≤ now + 60`, HEAT §4 step 1).
- **#9 POIs** are the desk-side operational status of a map point; it never emits a frame and never reaches a
  phone.
- Every write answers with the artifact it created (`id`/`msg_id`, `frame_hex`, `created_at`, `ttl_sec`) so the
  desk can display exactly what went out.

### 6.3.1 `PATCH /org/v1/reports/{id}` accepts exactly two `status` values **[FROZEN spellings]**

```json
{"status":"resolved"}          // 200 — a RESOLVE frame is signed and returned
{"status":"dismissed"}         // 200 — desk-only closure, no frame
```

- **Accepted: `"resolved"` and `"dismissed"`. Nothing else.** Every other value — `"ack"`, `"acknowledged"`,
  `"new"`, `"active"`, `"escalated"`, `"expired"`, `"open"`, `""`, a number, or a body with neither `status`
  nor the tolerated legacy `action` — is
  **`400 {"error":"invalid_status"}`**, which is the server's own wording and its own code for it
  (`server/org/server.mjs:446-448`, commented there as *"frozen spellings"*). There is no third status and no
  "acknowledge" transition on the wire.
- **`"ack"` is not a status.** It is the desk's own word for "a human has looked at this". It changes no wire
  field, so it can never make a report look terminal and can never block a later Resolve/Dismiss. Sending it is
  the exact defect the platform rehearsal found (the desk invented a status the server rejects —
  `docs/ops/PLATFORM-REHEARSAL.md` on `test/platform-e2e` @ `5cc3a48`).
- **Workflow consequence:** the desk offers **Resolve** and **Dismiss** from every non-terminal state — `active`
  and `escalated`, `escalated` included — and offers neither on a terminal report (`resolved`, `dismissed`,
  `expired`); "acknowledged" is presentation only, so it is never a step you must take before resolving.
- **Resolution renders only after the signed RESOLVE frame arrives** (§6.3 rule 4). The HTTPS `200` records the
  organizer's decision; the card closes when the verified frame is in hand (`resolution_frame_hex`, or the same
  frame later arriving through `GET /device/v1/reports/active` → `frames[]`, §5.2).
- Response: `200 {"report_id","id","status","action","resolved_at","resolution_status","resolution_frame_hex",
  "resolution_kind","emitted"}` — `emitted:false` on a repeat, because patching is idempotent per `report_id`.
- The legacy body `{"action":"resolve"|"dismiss"}` is still accepted by the deployed server
  (`server/org/server.mjs:445`, kept so nothing breaks mid-flight). It is **not** the contract and no desk may
  send it: `{"action":…}` bodies are listed as absent in §6.
- `POST /org/v1/reports/{id}/resolve` also exists in the deployed server as a path alias that forces
  `status:"resolved"` (`server/org/server.mjs:435`, `442`). It is **not** in the frozen list — do not use it.
- `{"status":"resolved"}` on an already-closed report is not a `409`: the server answers `200` and emits no second
  frame (§6.3 rule 4, §6 "Deliberately absent").

### 6.3.2 The desk feed shape today **[settled on `feat/org-backend` @ `ba73a3d`]**

`GET /org/v1/reports` maps each row through `deskReportDto` (`server/org/reports.mjs:196-229`): the LOW-6 DTO
plus **both** fields and the organizer extras.

- `state` = the LOW-6 lifecycle (`active | escalated | expired | resolved | dismissed`), read-only, recomputed on
  every read (`:202`);
- `status` = the organizer workflow (`new | ack | resolved | dismissed`, `:203` via `workflowStatusOf`,
  `:178-185`) — `new` while the desk has not acted, and only `resolved`/`dismissed` are ever written (§6.3.1);
- extras: `id`, `category_name`, `threshold`, `ttl_sec`, `votes_to_threshold`, `age_sec`, `expires_in_sec`,
  `resolved` (bool, true only for `state:"resolved"`), `resolution_status`, `resolved_at`, `resolved_by`,
  `resolution_frame_hex`;
- the envelope carries `counts` = lifecycle by name (`total`/`active`/`escalated`/`resolved`/`expired`, computed
  over `state`) **plus** a `workflow` breakdown (`new`/`ack`/`resolved`/`dismissed`) —
  `server/org/server.mjs:557-575`;
- `?status=` filters the workflow field; `?state=` is an additive lifecycle filter (`server.mjs:546-556`).

This settles the v1.3 divergence: a v1.2-era server emitted **one** `status` key carrying the lifecycle and no
`state` key at all, which is why the desk keeps the `state`-or-`status` fallback in §6.3. The fallback is
compatibility, not defensive noise: it is what lets one desk build run against both server generations.

### 6.1 `POST /org/v1/announcements` body **[RULED]**

```json
{"kind":"alert","text":"Gate 3 is closed, use Gate 4","audience":{"kind":"all","zone_ids":[]},"priority":0}
```

| Field | Type | Rule |
|---|---|---|
| `kind` | string or int | **`0x01` = alert** (`"alert"`, `1`) and **`0x02` = stage_update** (`"stage_update"`, `2`). Both are valid kinds — neither one is the only one. |
| `text` | string | The frame body as UTF-8. `kind 0x01`: **1..200 bytes** of alert text. `kind 0x02`: the SPEC §5.4 stage JSON — `{"stage":"Main","act":"…","next":"…","queue_min":12,"crowd":3}`, `stage` + `act` required — serialised, **1..392 bytes**. |
| `audience` | object | `{"kind":"all","zone_ids":[]}` (default when absent) or `{"kind":"zones","zone_ids":[0..63,…]}`. Zone scoping filters which devices *render* it; the signed frame itself is a `BROADCAST_ID` broadcast (§14.12). |
| `priority` | int | **0..2**, default `0`. Desk-side ordering only: it is not in the frame and cannot be pushed to phones. |

`title`, `body`, `expires_ts`, `severity` and a nested `stage` object are **not** fields of this body —
`title`/`body` are [SUPERSEDED] (§14.2). `ttl_sec` is chosen by the server (default **1800**, range 1..21600,
§9 row 13).

### 6.2 `GET /org/v1/announcements` item shape **[RULED route; shape pinned here]**

```json
{"announcements":[{"id":"<16 hex>","msg_id":"<16 hex>","kind":"alert","key_id":1,
  "created_at":1797099900,"ttl_sec":1800,"expires_ts":1797101700,
  "priority":0,"audience":{"kind":"all","zone_ids":[]},
  "text":"Gate 3 is closed, use Gate 4","frame_hex":"<hex of the exact signed BCAST frame>"}]}
```

`id` and `msg_id` are the same value (the frame's `msg_id`), carried under both names so neither client has to
change its mapper. `?since=<unix>` filters on `created_at`. The phone-side shape is §5.3.

### 6.4 `GET /org/v1/keys` — the organizer **public** keys, so a phone can verify a desk frame **[FACILITY — unauthenticated, cacheable]**

**Why this route exists.** A phone accepts a desk frame only if it holds the organizer's **public** key at the
frame's `key_id`: the id must be 1..8 and known, `src_id` (header bytes 20..28) must equal `SHA-256(pk)[0..8]`,
and the 64-byte Ed25519 signature over `header(hops=0) ‖ payload` must verify under that `pk` (§7.1, §7.2). No
frame carries `pk` and it cannot be derived from one, so without a way to fetch it **nothing verifies a desk
announcement**: both app trust stores ship empty on purpose and the only pre-existing routes to `pk` were a paste
on every handset or a debug-only bundled anchor (`docs/ops/ANNOUNCE-KEY-TRUST.md` §1-§3). `/org/v1/health` tells a
probe the `org_key_id` but deliberately serves no key material (§6 facilities), so the material needed its own
route rather than a second spelling bolted onto health — the §6 rule ("a duplicate route is a defect, an
operational route is a facility") puts this here, next to `/health` and `/users`.

**Request.** `GET /org/v1/keys` — no body, no query, **no `Authorization` header**. `OPTIONS` answers `204`.

**Response `200`:**

```json
{
  "keys": [
    {"key_id": 1, "pk_hex": "<64 lowercase hex>", "src_id": "<16 hex>",
     "created_ts": 1797100000, "status": "active"},
    {"key_id": 2, "pk_hex": "<64 lowercase hex>", "src_id": "<16 hex>",
     "created_ts": 1796000000, "status": "retired"}
  ],
  "authoritative_key_ids": [1, 2],
  "precedence": "server_wins",
  "collisions": [],
  "server_time": 1797100000
}
```


**Worked example — a real desk whose `key_id 1` is NOT the demo key (the production case).** Actually captured
from this server (`server/org/server.mjs` `createOrgServer`, fixed clock, curl); the desk's own pk and `src_id` are
replaced by the live desk's *public* values so the collision reads as it does in the field:

```http
$ curl -si https://desk.example/org/v1/keys
HTTP/1.1 200 OK
content-type: application/json; charset=utf-8
cache-control: public, max-age=300, must-revalidate
access-control-allow-origin: *
x-content-type-options: nosniff
etag: "73020c6806231a161fbefd6965b1ef7a"
```

```json
{"keys":[{"key_id":1,
          "pk_hex":"fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b",
          "src_id":"332fdabfc91856f6","created_ts":1797100000,"status":"active"}],
 "authoritative_key_ids":[1],
 "precedence":"server_wins",
 "collisions":[{"key_id":1,
                "conflicts_with":"debug_bundled_demo_key",
                "bundled_pk_hex":"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
                "bundled_src_id":"21fe31dfa154a261",
                "served_pk_hex":"fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b",
                "served_src_id":"332fdabfc91856f6",
                "resolution":"server_wins"}],
 "server_time":1797100000}
```

Revalidation is free — the tag above answers `304` with no body:

```http
$ curl -si -H 'If-None-Match: "73020c6806231a161fbefd6965b1ef7a"' https://desk.example/org/v1/keys
HTTP/1.1 304 Not Modified
cache-control: public, max-age=300, must-revalidate
etag: "73020c6806231a161fbefd6965b1ef7a"
```

**Worked example 2 — same route after a rotation** (`ORG_SIGNING_KEY_ID` 1 → 2 on the same database; captured):
the old slot is served as `retired` so frames it already signed still verify, and it is still authoritative:

```json
{"keys":[{"key_id":1,"pk_hex":"d75a9801…","src_id":"21fe31dfa154a261","created_ts":1797100000,"status":"retired"},
         {"key_id":2,"pk_hex":"16883fb25365889d9a57ee33cf566523e41335c55cf802f259c5de49c4e6eded","src_id":"435456b970e3176e","created_ts":1797100000,"status":"active"}],
 "authoritative_key_ids":[1,2],"precedence":"server_wins","collisions":[],"server_time":1797100000}
```

**Worked example 3 — a dev desk signed with the DEMO seed at `key_id 1`** (ANNOUNCE-KEY-TRUST §4 Path C): identical
shape, `collisions: []`, because here id 1 **is** the bundled demo key and a debug phone needs no import at all.

```json
{"keys":[{"key_id":1,"pk_hex":"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a","src_id":"21fe31dfa154a261","created_ts":1797100000,"status":"active"}],
 "authoritative_key_ids":[1],"precedence":"server_wins","collisions":[],"server_time":1797100000}
```

**The exact field names are the contract** (pinned by `server/org/server.test.mjs`, so a rename cannot happen
silently): top level is exactly `{keys, authoritative_key_ids, precedence, collisions, server_time}`; each
`keys[]` entry is exactly `{key_id, pk_hex, src_id, created_ts, status}`; each `collisions[]` entry is exactly
`{key_id, conflicts_with, bundled_pk_hex, bundled_src_id, served_pk_hex, served_src_id, resolution}`. The only
values a client may branch on are `status` (`active` / `retired`), `precedence` (`server_wins`) and
`conflicts_with` (`debug_bundled_demo_key`) — everything else is data.

| Field | Meaning |
|---|---|
| `keys[]` | Every organizer slot this desk serves, `key_id` ascending. **Public material only** — there is no seed, private key or secret field, and none may ever be added (the response edge refuses a seed-shaped field, §9 below). |
| `keys[].key_id` | 1..8 (SPEC §3; `0` is the self-signed report/vote key and is never an organizer slot). |
| `keys[].pk_hex` | The 32-byte Ed25519 **public** key as 64 lowercase hex. |
| `keys[].src_id` | `SHA-256(pk)[0..8]` hex, **derived** by the server from `pk_hex` and never hand-written. A phone that finds `src_id` disagreeing with `pk_hex` must reject the whole entry. |
| `keys[].created_ts` | Unix second this `pk` **started being served** for that slot (not the process start, not the last restart). |
| `keys[].status` | `active` = the key the desk signs with now (exactly one). `retired` = a key the desk used to sign with; **still served so old frames verify**, and a client must refuse *new* frames under it. `revoked` is deliberately **not** defined in v1: a retroactive rejection rule no shipping build implements would be a lie on the wire. A compromised key is handled by rotating to a different slot. |
| `authoritative_key_ids` | Ascending, exactly the ids present in `keys[]`. The explicit statement of "for these ids, the `pk_hex` in THIS response is the desk's key". |
| `precedence` | Closed token, `"server_wins"` in v1. See the collision rule below. |
| `collisions[]` | Empty, or one entry per served slot whose id collides with a key a client may already bundle. See below. |
| `server_time` | The **server's** clock (same field and reason as §5.3): a phone with a wrong clock must not judge `created_ts` by its own time. |

**Cache headers are honest.** Public key material is not a credential, it is identical for every client, and
hiding it from a cache buys nothing — so unlike every other route in this service (`cache-control: no-store`, §4)
this response is:

```
cache-control: public, max-age=300, must-revalidate
etag: "<32 hex — SHA-256 of the exact response bytes>"
```

`must-revalidate` (not `stale-while-revalidate`) is deliberate: after 300 s a cache **must** revalidate, so a
rotated-away key can never be hidden by a stale entry, and revalidation is a bodyless `304` because the ETag is
content-derived (a rotation changes it). Five minutes is shorter than the 1800 s announcement TTL, so a phone that
fetches keys on the same cadence as announcements always verifies inside the window. `If-None-Match` is honoured;
`x-content-type-options: nosniff` is unchanged.

**Authentication: none, on purpose.** The material is public by definition — it is the half of an Ed25519 pair a
signature is verified with, and it is already printed on the desk host and inside every frame's `src_id`. A bearer
here would protect nothing, and would make the one route a fresh install needs the one route a fresh install cannot
call.

**Threat model — what a hostile TLS termination gains, and what it does not.** A phone that fetches this over
HTTPS trusts TLS for the *identity of the host*; it has no other way to bind a key to "the desk at this festival".
So:

| Attacker | Can they? | Why |
|---|---|---|
| Passive network observer | **No.** | The response is public material; there is no credential in the request or the response to steal. |
| Anyone on the internet | **No.** | Nothing is authorized by holding a key from this route; every desk route still needs its bearer (§3), and a device cannot act on `/org/v1` with it. |
| A hostile **TLS termination** (compromised proxy, wrong vhost, MITM with a trusted-for-the-attacker certificate) | **Yes — it can substitute a key and then forge frames it signs itself.** This is the real limit of the design and it is not hidden: the phone trusts the host it fetched from. What bounds it: (a) the operator reads the desk's real `src_id`/fingerprint off the host (`node tools/org/desk_org_uri.mjs`) and the phone **shows the fingerprint it fetched** — the same human check Path A's paste dialog performs, so a substitution is visible at the one moment a human is looking; (b) the substitution is not retroactive: frames already verified, and keys already imported, are unaffected; (c) the attacker gains *nothing about the desk's private key* — it can only speak in a key it controls, so it cannot produce a frame that verifies under the desk's real `src_id`. |
| Stolen phone / forensic dump | **No.** | `pk_hex` is public; the seed lives only in `/etc/linkup-org/org.env` (`root:root 0600`) on the desk host. |
| A cache (CDN, proxy, browser) | **No.** | Only public keys move; `must-revalidate` bounds staleness at 300 s and the ETag makes a rotation observable. |

The comparison to keep in mind: this is strictly **better** than the status quo it replaces. A paste or a bundled
anchor is verified once, by hand, and then trusted forever with no way to learn that the desk rotated; a fetched
key ring can be re-read, is versioned by `server_time`/`created_ts`, and states which key is current. What it
cannot do is prove the host — do not describe it as doing so.

**The `key_id 1` collision, and the tie-break every client must implement [RULED].** The live desk signs with
`ORG_SIGNING_KEY_ID=1`, and **DEBUG** builds bundle the RFC 8032 demo key at `key_id 1`
(`android/app/src/debug/assets/org_keys.json`, `ios/.../DeskTrustAnchor.generated.swift`). They are different keys
(`src_id` `332fdabf…` vs `21fe31df…` for the current live desk, `docs/ops/ANNOUNCE-KEY-TRUST.md` §1), and a phone
cannot hold both under one id — the trust table is indexed by `key_id` (§7.2). So the response states the rule
instead of leaving it to be inferred from two hex strings:

1. Build the trust table from `keys[]`. Every entry is authoritative for its own `key_id` — that is what
   `authoritative_key_ids` says out loud.
2. If a **fetched** key shares an id with a **bundled or previously imported** key and the `pk_hex` differs, the
   **fetched** key wins (`precedence: "server_wins"`) — with one trigger for the UI: it replaces the demo key, so
   a debug build that preloaded demo key 1 stops verifying demo-signed broadcasts after the fetch (§2 of
   ANNOUNCE-KEY-TRUST, same cost as Path A). Show the operator the `src_id` fingerprint of what was adopted.
3. Verification of a frame: id → `pk` from the table; the frame verifies only if `payload[0]` is a known slot,
   `src_id` matches, and the signature checks. A frame under a **retired** slot verifies if it is old; a client
   must not accept *new* frames under `status: "retired"`.
4. A wrong guess is not silent: keeping the demo key at id 1 produces `src_id` rejection
   (`verifyAnnouncementFrame` → `{ok:false, reason:"src_id"}`), which is the observable failure the Kotlin/Swift
   receive paths already report as `ORGANIZER_SOURCE`.

`collisions[]` makes the specific case machine-readable rather than a comment in a doc:

```json
{"key_id":1,"conflicts_with":"debug_bundled_demo_key",
 "bundled_pk_hex":"d75a9801…","bundled_src_id":"21fe31dfa154a261",
 "served_pk_hex":"fc7eba49…","served_src_id":"332fdabfc91856f6",
 "resolution":"server_wins"}
```

It is present exactly when the served slot holds a **different** key from the one debug builds bundle. An empty
array is meaningful too: a dev deployment signed with the demo seed (§4 Path C of ANNOUNCE-KEY-TRUST) reports no
collision because id 1 here **is** the demo key, and a debug phone needs no import at all. Retired slots keep
their own distinct id (`ORG_RETIRED_KEYS`, §9), which is the escape hatch from the collision: rotate to slot 2
and slot 1 stays served as `retired` for the frames it already signed.

**Rotation, as the server implements it.** The ledger is a table (`org_keys`), not memory, so a rotation survives a
restart. On every boot the active slot is upserted (`created_ts` kept while `pk_hex` is unchanged), every other slot
still marked `active` becomes `retired`, and `ORG_RETIRED_KEYS` may import an old key whose seed this host has never
held. `key_id` is the slot, so re-signing a *different* key under the *same* id replaces the served `pk_hex` and
historic frames under that id stop verifying — that is the blast radius ANNOUNCE-KEY-TRUST §4 already documents and
the reason `install.sh --rotate-key` warns that every phone must re-import.

**Errors.** `405 {"error":"method_not_allowed"}` + `Allow: GET, OPTIONS` for any other method; `404` for any other
path. There is no `401` and no `403` on this route, and no `400` other than the shared transport ones (§4).

**Client contract, in one paragraph.** Fetch `GET /org/v1/keys` over HTTPS on start and whenever announcements are
polled (≤ 300 s staleness otherwise). Replace bundled/imported keys by `key_id` per `authoritative_key_ids` +
`precedence` (§6.4 above) and show the operator the adopted `src_id`. Verify every desk frame (BCAST 0x01/0x02/0x03,
RESOLVE 0x05, HEATMAP 0x06) against that table. Treat a fetch failure as "no new keys": a phone that already holds
a key keeps verifying with it (offline-first, §11), and a phone that holds nothing still shows the honest
`unknown_key` rather than a fake "verified". *Not implemented on either app yet — see §16 / the branch that adds
this endpoint for what remains device-side.*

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
| `ttl_sec` | `u16` BE; default **1800** (SPEC allows 1..21600; the desk should not publish longer than the shift) |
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
| VOTE `0x04` payload (44 B: `vote 1\|0`, `report_id[8]`, `voter_pk[32]`) | LOW-6 §2.2 |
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

> **The numeric contract, unambiguously [RULED].** `category` is **an integer in `0..9`** — the ten LOW-6 §3
> categories, in this order: `0` overcrowding, `1` medical, `2` fight, `3` lost_person, `4` fire_smoke,
> `5` blocked_exit, `6` toilets_unusable, `7` no_water, `8` spill_flooding, `9` long_queue. The id strings in the
> table above are **UI labels, never a wire value**: nothing may be sent, stored, or compared as
> `"overcrowding"`. `10..255` → **drop** (LOW-6 §2.2, `core/reports/report.mjs`).
>
> There is **no severity field, no free text and no photo** anywhere in this contract. The 44-byte REPORT payload
> is exactly `key_id 0x00 | kind 0x03 | ver 0x01 | category | lat_e6 | lon_e6 | reporter_pk[32]`, and the position
> is **the phone's own GPS fix at 1e-6 degrees** (`i32`, half away from zero) which MUST lie inside the festival
> bbox `lat 43.945..43.985`, `lon 28.610..28.665` (inclusive) or the frame is dropped (LOW-6 §2.2). Urgency is
> derived from the category's Yes threshold and the exact vote count — never from a client-chosen number.
>
> **The desk front-end is wrong today and must be corrected:** `organizer-web/` invents **five string categories**
> and a **severity** field. Both are [SUPERSEDED] — ten numeric categories `0..9`, no severity (task `f27a7b4e`
> ORG-WEB, §13).

Lifecycle rules the desk must render exactly in **`state`** (LOW-6 §4.4, first match wins — this is the read-only
field of §6.3; the organizer's own `status` is separate): `resolved` → `expired`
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

### 8.4 No free text on reports; no annotation route **[RULED]**

- **[FROZEN]** LOW-6 §5: "No personal data, no free text: frames carry only the category, the position, the time
  and the anonymous key." A report **must not** carry a note, a photo, a name, a severity or a device model.
- Therefore the v0 DTO's `note` (≤280 chars), `photo_b64` (≤96 000 chars), `severity` and coarse position are
  **[SUPERSEDED]** (`OrgReport.kt` §5.5, §8.2).
- v1 proposed a desk-side `POST /org/v1/reports/{id}/annotation`. The frozen route list contains **no annotation
  route**, so v1.1 removes it **[SUPERSEDED]**: the desk must not depend on one, and the annotation field in the
  shipped desk has to be removed (or kept strictly in browser memory and never posted) until the lead adds a route.
- If it is ever re-added, these invariants are already fixed: organizer-only, ≤280 chars, never attendee-visible,
  never inside a signed frame, purged with the report.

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
| 10 | Announcement retention (server) | 200 records / oldest dropped; `created_at + ttl + 300` bound | this doc (§15.5) |
| 11 | Announcement alert body | 1..**200** UTF-8 bytes | SPEC §5.3 |
| 12 | Announcement stage JSON | 1..**392** bytes | SPEC §5.3/§5.4 |
| 13 | Announcement `ttl_sec` default | **1800** (range 1..21600) | this doc (§15.5) |
| 14 | Heat snapshot TTL / re-emit | **300 s / 90 s** | UPLINK-API §9 |
| 15 | Heat aggregation window | 180 s; 3 distinct reporters; organizer override fresh < 900 s | HEAT §4 |
| 16 | Zone override freshness | `now − updated_at < 900`, `updated_at ≤ now + 60` | HEAT §4 step 1 |
| 17 | `/loc` mailbox | 120 s TTL, 120 req/min/IP, 2048 B | UPLINK-API §9 |
| 18 | Generic body cap | 4096 B → `413` | UPLINK-API §3 |
| 19 | Desk login attempts | 10 / 15 min / IP (pinned) | this doc |
| 20 | Desk session lifetime | 12 h idle, 7 d absolute (pinned) | this doc |
| 21 | Mailbox / RAM caps | `/loc` 50 000 mailboxes; rate table pruned per request | UPLINK-API §9 |
| 22 | Storage | **SQLite in WAL mode** at `/var/lib/linkup-org/org.db` (`ORG_DB_PATH`), `node:sqlite`, zero npm deps | §4, §15.4 **[RULED]** |
| 23 | Report retention | **7 days** hard cap, or the category TTL if sooner | §4 **[RULED]** |
| 24 | Audit retention | **30 days** (`audit` table: `ts, actor, action, target`) | §4 **[RULED]** |
| 25 | Desk password hash | scrypt `N=16384, r=8, p=1, keylen=32`, per-user salt; roles `organizer`/`lead` | §3 **[RULED]** |

---

## 10. Desk screens (`organizer-web/`)

Inventory derived from the existing prototype (`organizer-web/index.html` sections 01–03, `domain.js`) plus the
LOW-6 organizer capability. The prototype is the visual baseline; the mock service is replaced by the nine frozen
`/org/v1` routes of §6 — and by nothing else.

| # | Screen / panel | Content | Route | Status |
|---|---|---|---|---|
| 1 | **Report map** (01) | zone polygons (`fixtures/map/nibiru.geojson`), dots by **numeric category `0..9`** icon, escalation styling, "~N" (BLE) vs exact counts (sync) | `GET /org/v1/reports`, `GET /org/v1/heat` | prototype exists — category rework needed |
| 2 | **Incoming reports** (02) | list filtered by **workflow `status`** (`new/ack/resolved/dismissed`) and by **numeric** category; the LOW-6 lifecycle **`state`** (`active/escalated/expired`) is shown as a badge per row, with the `state`-or-`status` fallback (§6.3); newest first | `GET /org/v1/reports` | prototype exists (filter + numeric categories + both fields) |
| 3 | **Report detail** | category label from LOW-6 §3, position (6 dp from `lat_e6`/`lon_e6`), `created_at`, exact `yes`/`no`, threshold, **both** the `state` badge (read-only lifecycle) **and** the `status` chip — with **Resolve** and **Dismiss** as the only actions, `Acknowledged` being presentation-only (§6.3.1); **no annotation field, no severity** | `PATCH /org/v1/reports/{id}` | partial — annotation + severity removed; both fields required |
| 4 | **Escalations queue** | only `state == escalated` (Confirmed), oldest first — the operational hit list. Filters on the **lifecycle**: `?state=escalated` when the server offers it, else client-side on `state` (§6.3 rule 6), while still showing `status`. Its count is `counts.escalated`, never a client tally (§6.3) | `GET /org/v1/reports` | new |
| 5 | **Announcement composer** (03) | `kind` `0x01` alert (text ≤200 UTF-8 bytes, live counter) or `0x02` stage_update (stage JSON ≤392 bytes); `audience` all/zones; `priority` 0..2; publish shows the signed frame id and state | `POST /org/v1/announcements` | prototype has a mock gateway |
| 6 | **Announcement history** | what was published, when, by which `key_id`, `msg_id`, `frame_hex` | `GET /org/v1/announcements` | new |
| 7 | **Heat panel** | zone list with the level the signed frame carries + freshness countdown (15 min). **Read-only**: an override is the uplink/operator action (`POST /organizer`), not a desk route | `GET /org/v1/heat` | new |
| 8 | **Session panel** | `username`, `role`, signer `key_id` + 8-hex fingerprint (`OrganizerKeyFingerprint`), log out. Identity comes from the login response — **there is no `/whoami`** | `POST` / `DELETE /org/v1/session` | new |
| 9 | **Venue panel** | which venue/zone fixture this deployment serves | `GET /org/v1/venues` | new |
| 10 | **POI status** | per-point `open`/`busy`/`closed`/`moved` | `PATCH /org/v1/pois/{id}` | new |

The desk is a **web app served from the same origin** (`https://linkup.zuik.us.to/`, static files under
`/opt/linkup-uplink/site`), so `/org/v1` is same-origin and CORS stays closed for the desk. The prototype's
local-storage state is demo-only and is not part of v1 (§13). A call to any route outside §6 and its two facilities — `/login`,
`/logout`, `/whoami`, `/heat/{zone}`, `/reports/{id}/resolve`, `/device/v1/heatmap` — is a defect, not a variant.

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

**Heat.** Phone with "Share crowd data" ON posts signed uplinks (`POST /crowd`) and fetches the signed snapshot
from the **uplink** host (`GET /heatmap`, UPLINK-API §5 — there is no device heat route, §5.4); zone levels come
from the signed frame; a fresh organizer override wins in the next snapshot.

**Degraded modes.** No network → everything above still works over BLE except desk visibility; server down →
the client sees `500`/transport errors (there is no `503` state in the closed error set, §4), keeps queueing
(backoff 30 s → 900 s, ≤ 50 items, exp. backoff `min(900, 30·2^(n−1))`), BLE unaffected; no organizer key → the
phone can read, cannot resolve/publish.

---

## 12. Privacy invariants (non-negotiable)

1. **[FROZEN]** Reports carry **no free text, no photo, no name, no device model, no `user_id`** — only
   category, the reporter's own GPS fix, time and the anonymous key (LOW-6 §5).
2. **[FROZEN]** The anonymous reporting key is separate from `user_id`, the LOW-2 identity key `ik` and the
   location key `pk`; never displayed, never linked to a name (LOW-6 §5).
3. **[RULED]** Device auth is the install's Ed25519 pubkey as a bearer token, proven once by an enroll
   signature; no accounts, no e-mail, no password, no contacts, no address book.
4. **[FROZEN]** The desk never receives anything a phone would not broadcast to all phones: reports, votes,
   resolutions, announcements and the signed heatmap.
5. There is **no annotation route** in v1.1 (§8.4): when one is added it stays organizer-only, bounded and
   purged with the report, and it never reaches a phone or a signed frame.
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
| `f27a7b4e` **ORG-WEB** | (web owner) | desk UI on the nine frozen `/org/v1` routes | `organizer-web/**` (replace `mock-service.js`, `createMockGateway()`) | screens §10 items 1–10 usable; **only** §6 routes are called; **numeric** categories `0..9` and **no severity** (§8.2); composer sends `{kind, text, audience, priority}`, alert ≤200 B / stage JSON ≤392 B; identity from the login response (**no `/whoami`**); no direct BLE/gateway from the browser |
| `f0ff4363` **ORG-IOS** | (iOS owner) | device sync + organizer view | `ios/LinkUp/**` (sync client, announcements, report list), tests | enrolls (§5.0, 55-byte preimage) then posts/fetches §5.1–§5.3 with the same frame codec as BLE; bearer = install pubkey hex; no new key; sync stays off unless configured |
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
10. **No role hierarchy beyond `organizer` and `lead`** (§3); no desk role below organizer, no per-zone operator
    assignment.
11. **No editing or deleting a published announcement** — publish a new one; frames are immutable and signed.
12. **No deleting reports** — only resolve (signed) or let them expire (TTL / `no > yes + 1`).
13. **No device attestation** in v1 (App Attest / Play Integrity is an open human-lead decision).
14. **No cross-region replication, no HA, no database** — single origin, RAM-first, documented restart semantics.
15. **No over-the-air organizer *secret* handling** (SPEC §7.2: keys come preloaded, from a scanned QR, or — since
    §6.4 — as the **public** ring fetched from `GET /org/v1/keys`). The seed never leaves the desk host; what is
    fetched is the verification half only, and a fetched key may always be replaced by the same paste/QR path.
16. **No offline desk** (the prototype's local-storage mode is demo-only), no service worker caching of `/org/v1`.
17. **No third-party organizer/event API integration** (ticketing, BaaS, etc.).

---

## 15. Open questions

Blocking = an agent cannot finish without an answer; the pinned default applies until then. **Rows marked
RESOLVED are no longer questions** — the lead's ruling decided them, and the body of this document already
implements the answer.

| # | Question | Answer / pinned value | Status |
|---:|---|---|---|
| 15.1 | `CONTRACT v0` text itself (never reached the ORG-SPEC dispatch) | reconstructed from LOW-6/SPEC/uplink + client WIP (§0); the route list is no longer reconstructed — it is the lead's frozen list | RESOLVED |
| 15.2 | Desk auth mechanism, roles, login rate limit, session lifetime | `POST /org/v1/session {secret}` → opaque bearer; `DELETE /org/v1/session`; users with scrypt hashes; roles `organizer`/`lead`; 10 attempts / 15 min / IP; 12 h idle, 7 d absolute; identity returned by login only (**no `/whoami`**) | RESOLVED (ruling) |
| 15.3 | `Venue` fields | one venue per deployment: `{venue_id, name, bbox, zone_count, timezone}` | open (no blocker) |
| 15.4 | Storage model | **SQLite WAL** at `/var/lib/linkup-org/org.db`; reports 7 d, audit 30 d; no PII column | RESOLVED (ruling) |
| 15.5 | `announcements` shapes, default `ttl_sec`, retention | desk body §6.1, desk item §6.2, device shape §5.3; `ttl 1800` (max 21600); 200 records / oldest dropped | RESOLVED (ruling + pinned) |
| 15.6 | Desk annotation endpoint | **removed** — the frozen list has no annotation route (§8.4) | RESOLVED (ruling) |
| 15.7 | Category count 10 (LOW-6) vs 12 (dispatch) | **10, numeric codes `0..9`**, no severity, no free text, no photo; GPS fix at 1e-6 inside the bbox (§8.2) | RESOLVED (ruling + LOW-6) |
| 15.8 | Server-side signing vs upload of pre-signed frames | server-side signing with `key_id` from env, so the browser never holds a key | open (default pinned) |
| 15.9 | Device namespace and routes | `POST /device/v1/enroll`, `POST /device/v1/frames`, `GET /device/v1/reports/active?since=`, `GET /device/v1/announcements?since=` (§5) | RESOLVED (ruling) |
| 15.10 | Does the desk need a heat proxy / a zone-override route? | desk **reads** `GET /org/v1/heat`; overrides stay on the uplink `POST /organizer`; no `/org/v1/heat/{zone}` | RESOLVED (ruling) |
| 15.11 | Attestation before public exposure | out of v1; keep the aggregator non-public until the human lead decides (UPLINK-API §13.1) | open |
| 15.12 | Announcement audience scoping | body accepts `audience {kind:"all"\|"zones", zone_ids[]}`; the signed frame stays a `BROADCAST_ID` broadcast, so `zones` only filters rendering | RESOLVED (ruling) |
| 15.13 | The **path** of the enroll exchange (the ruling fixed its preimage, not its path) | pinned to `POST /device/v1/enroll`, the only path any implementation serves; if the lead prefers another path it is a one-line change in §5.0 + `server/org/server.mjs` | open (default pinned) |
| 15.14 | `403 not_signer` and the `lead` role's extra powers | `lead` may manage desk users; both roles may resolve and publish | open (default pinned) |
| 15.15 | Enroll success shape and the device bearer: pubkey (§3 rule 3, §5.0) or an opaque token? | **RESOLVED in the server's favour of the contract:** `201 {enrolled, install_pubkey, device_token, token_kind}`, bearer = the pubkey hex, nothing expires; the 56-byte preimage is verified first and the 55-byte one only as a rollout bridge (§5.0, `server.mjs:917-950`) | RESOLVED (`ba73a3d`) |
| 15.16 | Does `GET /org/v1/reports` emit `state` **and** `status`, as §6.3 promises? | **YES as of `ba73a3d`:** `state` (lifecycle) + `status` (workflow) + `counts.escalated` over `state`, `?status=`/`?state=` filters (§6.3.2) | RESOLVED (`ba73a3d`) |
| 15.17 | `PATCH /org/v1/reports/{id}` vocabulary | **closed, not a question:** exactly `{"status":"resolved"}` or `{"status":"dismissed"}`; anything else, `"ack"` included, is `400 {"error":"invalid_status"}` (§6.3.1) | RESOLVED (server enforces it) |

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
- **Organizer key distribution** (§6.4): `server/org/keys.mjs` (the ring + the precedence rule),
  `server/org/server.test.mjs` (`ORG-KEYS …` suites), `server/org/conformance.test.mjs` (`keys:` step),
  `docs/ops/ANNOUNCE-KEY-TRUST.md` §4 Path D, `tools/org/desk_org_uri.mjs` (the operator's fingerprint check).
- **Prototype (visual baseline, not the service)**: `organizer-web/` (`index.html` sections 01–03, `domain.js`,
  `mock-service.js`).
- Tasks: `ca41bd00` (this spec), `d2fa3447`, `f27a7b4e`, `f0ff4363`, `4971d189`, `4bbac11d`, `20231198` /
  `02a258ce` / `1837bea6` / `b5f734cf` (LOW-6 lineage), `ac613561` (uplink contract).

## Changes since `e806092`

Short delta for review — v1.1 corrects the route surface to the lead's frozen list (bus #7468) and the values the
ruling restated. Nothing outside this list changed.

| What was wrong in `e806092` | Corrected to | Why |
|---|---|---|
| login as `POST /org/v1/login` (alias `POST /org/v1/logout`) | `POST /org/v1/session` and `DELETE /org/v1/session` | frozen list; the `/login`, `/logout` aliases are gone |
| `POST /org/v1/session` body `{user, pass}` in the recovery notes | body `{secret}` only | frozen list |
| `POST /org/v1/reports/{id}/resolve` with `{}` | `PATCH /org/v1/reports/{id}` with `{status}` returning `{status}` | frozen list |
| `POST /org/v1/reports/{id}/annotation` | no annotation route at all | frozen list has none; §8.4 keeps the invariants in case it returns |
| `POST /org/v1/announcements` body `{kind:"alert",text}` / `{kind:"stage",stage}` | body `{kind, text, audience, priority}`; `0x01` alert **and** `0x02` stage_update both valid; `title`/`body`/nested `stage` gone | frozen list (was not a bare `{kind,text}`) |
| `POST /org/v1/heat/{zone_id}` with `{level}` | removed; desk reads `GET /org/v1/heat` → `{zones:[…]}`; overrides stay on the uplink `POST /organizer` | frozen list |
| `GET /org/v1/whoami` | removed; session identity is returned by `POST /org/v1/session` and nowhere else | frozen list |
| `GET /org/v1/heatmap` | `GET /org/v1/heat` | frozen list |
| `GET /device/v1/heatmap` | removed; phones use the uplink `GET /heatmap` | frozen list |
| error set mixed `503 report_sync_unavailable`, `409 duplicate_report` | closed set `400/401/403/404/405 (+Allow)/409/413/429/500`, `frame_hex_invalid` for a bad frame, duplicate frame = idempotent (never `409`) | frozen list |
| device token described only as "bearer install token" | token **is** the per-install Ed25519 pubkey hex, `POST /device/v1/enroll` proves possession | frozen list |
| no enroll preimage | `"linkup-device-enroll-v1" \|\| pubkey(32)` = 55 B, Ed25519 pure — **superseded in v1.3: the pinned preimage is `linkup-org-enroll-v1 \|\| ts(u32 BE) \|\| pubkey(32)` = 56 B, §5.0** | frozen list |
| storage "RAM + one JSON file, no DB" (§4, §15.4) | SQLite **WAL** at `/var/lib/linkup-org/org.db` | ruling stated the storage/auth/retention model; v1 had pinned RAM-only, so the text was corrected to the stated model and cross-checked against `server/org/db.mjs` |
| no retention numbers for reports/audit | reports **7 d**, audit **30 d** | ruling |
| roles "read-only vs can-sign" | `organizer` \| `lead`, scrypt password hashes | ruling |
| one `status` field, read as the LOW-6 lifecycle | **two** fields: `state` (LOW-6 lifecycle, read-only) and `status` (the only field `PATCH` writes; v1.3 narrows its wire values to `resolved`/`dismissed`, `ack` is presentation only — §6.3.1); `GET /org/v1/reports` returns both and the desk shows both (§6.3) | lead ruling: they are different fields and both are correct, so a reviewer does not re-open the same question |
| categories described in prose only | **numeric `0..9`**, with an explicit note that `organizer-web/` invents 5 string categories + a `severity` field and must be fixed | ruling: the desk front-end is wrong, the doc must be unambiguous |
| audience/priority left open | `audience {kind:"all"\|"zones", zone_ids[]}`, `priority 0..2` | ruling body + shipped desk/backend |

**Deliberately not changed:** every LOW-6 semantic (thresholds 3/10/25, per-category TTLs, `no > yes + 1`,
3 reports/600 s, 1 vote per report, first-vote-wins), the SPEC §5.3/§5.4 announcement frame layout and the
SPEC §7.1 preimage, the RESOLVE frame (`ttl 21600`), the bbox, the do-not-log rule and the privacy invariants.
Not one wire byte moved: the entire change is paths, request/response bodies, storage/retention values and
wording.

**Known implementation deltas — state at `feat/org-backend` @ `ba73a3d`** (recorded so nothing is silent; each item
is either closed or still open, and the contract above is the target):

1. **CLOSED (`ba73a3d`).** Enroll: the server serves `POST /device/v1/enroll` (`server.mjs:885`) with the
   `linkup-org-enroll-v1 ‖ ts(u32 BE) ‖ pubkey(32)` preimage verified first and the 55-byte contract preimage as a
   no-`ts` rollout fallback (`:917-921`), answers `201 {enrolled, install_pubkey, device_token, token_kind}` and
   accepts the pubkey hex as the bearer. §5.0 and §15.15 record the settled shape.
2. **PARTLY CLOSED (`eeea60d`, D4).** `/org/v1/login`, `/org/v1/logout`, `/org/v1/whoami` and `/org/v1/heatmap` are
   gone. Still served and **not** in the frozen list: `POST /org/v1/reports/{id}/resolve` (`server.mjs:579-580`,
   alias of the PATCH) and the `POST /org/v1/heat/{zone_id}` 405 stub (`:1167-1169`). `GET /org/v1/health` and
   `POST /org/v1/users` are **facilities**, served on purpose (§6).
3. `POST /org/v1/announcements` rejects `priority` on the alert branch and still accepts the legacy `title`/`body`
   pair; `stage_update` arrives as `type`/`stage`, not as `kind 0x02` + `text`.
4. Errors: `503 report_sync_unavailable` and a `409 duplicate_report` remain in the code path.
5. **CLOSED (`ba73a3d`).** `PATCH /org/v1/reports/{id}` accepts exactly `{"status":"resolved"|"dismissed"}` and
   answers `400 {"error":"invalid_status"}` for anything else, `"ack"` included (`server.mjs:589-592`); the legacy
   `{"action":…}` body and the `…/resolve` path alias are still tolerated. §6.3.1 is the contract.
6. **CLOSED (`ba73a3d`).** `GET /org/v1/reports` emits `state` (lifecycle) and `status` (workflow) plus
   `counts.escalated` over `state`, with `?status=` (workflow) and additive `?state=` (lifecycle) filters
   (`server/org/reports.mjs:196-229`, `server.mjs:546-575`). §6.3.2 records the settled shape.
7. **CLOSED (`ba73a3d`, D3).** The frame-rejection vocabulary is the closed `FRAME_DECODE_REASONS` set with one 400
   path, and `frame_hex_invalid` is reserved for non-lowercase-hex / wrong length (§4).

## Changelog

- **2026-12-13 — v1.5 (ORG-KEYS).** New facility `GET /org/v1/keys` (§6.4), added because nothing on a shipping
  build could verify a desk frame: both app trust stores ship empty on purpose and `/org/v1/health` names
  `org_key_id` without serving any key material. **(1)** Response shape `{keys:[{key_id,pk_hex,src_id,created_ts,
  status}], authoritative_key_ids, precedence, collisions, server_time}` — PUBLIC keys only, `src_id` derived as
  `SHA-256(pk)[0..8]`, retired/rotated slots served as `retired` so frames signed before a rotation still verify.
  **(2)** §4 gains its **one** cacheable response: `public, max-age=300, must-revalidate` + a content-derived
  `ETag` (every other route stays `no-store`), and the route is **unauthenticated by design** with the threat
  model written out — a hostile TLS termination can substitute a key and forge with it, bounded by the operator
  fingerprint check, and never learns the desk's private half. **(3)** The `key_id 1` collision between the live
  desk and the DEMO key DEBUG builds bundle is now stated on the wire: `authoritative_key_ids`,
  `precedence: "server_wins"` and a `collisions[]` entry naming the bundled demo key, so both app teams implement
  one precedence rule instead of inferring it. **(4)** `org_keys` table (public material only, no seed column) in
  §4, `ORG_RETIRED_KEYS` for importing an old public half. No contract route was added, removed or renamed; no
  frame byte moved; `/org/v1/health` is unchanged.
- **2026-12-13 — v1.4.** Synced to `feat/org-backend` @ `ba73a3d`; no route added, removed or renamed, no frame byte
  moved. **(1) §4:** the frame-decode row now carries the **closed** `FRAME_DECODE_REASONS` vocabulary restated from
  `core/reports` (`category`, `dst_id`, `key_id`, `length`, `not_bcast`, `out_of_bounds`, `payload_len`,
  `payload_version`, `signature`, `src_id`, `src_id_reserved`, `ttl`, `unknown_key`, `unknown_kind`, `vote_value`),
  the doc-only `bad_*`/`outside_bounds` spellings are named as gone, one `sendFrameRejection` 400 path is described,
  and `frame_hex_invalid` is narrowed to **non-lowercase-hex / wrong length only**. **(2) §6:** `GET /org/v1/health`
  and `POST /org/v1/users` are documented as **facilities** (deploy-gate smoke line, first lead account) with the
  rule *a duplicate route is a defect, an operational route is a facility*, distinct from the four duplicate aliases
  removed in `eeea60d`; they were previously and wrongly listed as absent. **(3) §6.3:** desk lifecycle rendering —
  badge from `state` with a `state`-or-`status` fallback for older servers, distinct presentations for `escalated`
  and `expired`, Escalated counter from `counts.escalated`. **(4) Settled, not pending:** §6.3.2 (desk feed carries
  `state` + `status` + lifecycle `counts`), §5.0 (enroll verifies the 56-byte preimage first and the 55-byte one as a
  no-`ts` rollout bridge; 201 is `{enrolled, install_pubkey, device_token, token_kind}`; bearer = pubkey hex),
  §15.15 and §15.16 RESOLVED, delta list items 1/5/6/7 closed.
- **2026-12-13 — v1.3.** Two spellings pinned after the platform rehearsal (`test/platform-e2e` @ `5cc3a48`) had
  to guess both and guessed wrong. **(1)** `PATCH /org/v1/reports/{id}` accepts exactly
  `{"status":"resolved"}` / `{"status":"dismissed"}`; any other value, `"ack"` explicitly included, is
  `400 {"error":"invalid_status"}` — new §6.3.1, route row #4 and §6.3 table/rule 3 corrected; the desk offers
  Resolve/Dismiss from every non-terminal state (including `escalated`) and "acknowledged" is presentation only,
  with no wire status; resolution still renders only after the signed RESOLVE frame (§6.3 rule 4).
  **(2)** The enroll preimage is pinned to the exact 56 bytes — domain `linkup-org-enroll-v1` (20 ASCII bytes) ‖
  `ts` as uint32 big-endian ‖ raw 32-byte pubkey, `ts` within ±300 s, `ts` validated before the signature — with a
  mismatch record naming the 55-byte `linkup-device-enroll-v1` form the v1.2 text and
  `ios/LinkUp/Services/OrganizerDeviceAPI.swift:93` carried (§5.0). §6.3.2 and §15.15-15.17 record the two
  server-shape divergences the rehearsal exposed (desk feed has no `state` key; enroll returns an opaque token).
  No route was added, removed or renamed; no frame byte moved.
- **2026-12-13 — v1.2.** `status` and `state` separated: `status` = organizer workflow (`new`/`ack`/`resolved`/
  `dismissed`, written only by `PATCH /org/v1/reports/{id}`), `state` = LOW-6 lifecycle (`active`/`escalated`/
  `resolved`/`expired`, read-only, from the network). Both are returned by `GET /org/v1/reports`, the desk renders
  both, `?status=` filters the workflow field, and the device route keeps LOW-6's frozen `status` name for the
  lifecycle (§5.2, §6.3, §8.2, §10, delta table). No route, body or frame changed.
- **2026-12-13 — v1.1.** Route surface rewritten to the lead's frozen list (bus #7468, ruling: the frozen list wins
  over `CONTRACT v0`): nine desk routes and four device routes, no `/login`, `/logout`, `/whoami`, `/heat/{zone}`,
  `/reports/{id}/resolve`, `/reports/{id}/annotation`, `/device/v1/heatmap`; announcements `{kind, text, audience,
  priority}` with `0x01` and `0x02` both valid; resolve via `PATCH … {status}`; heat via `{zones:[…]}`; closed error
  set with `405`+`Allow` and `frame_hex_invalid`; enroll preimage `"linkup-device-enroll-v1"\|\|pubkey(32)` and the
  pubkey hex as the device bearer; storage SQLite WAL at `/var/lib/linkup-org/org.db`; reports 7 d / audit 30 d;
  roles `organizer`/`lead` with scrypt; numeric categories `0..9` with no severity/free text/photo and the 1e-6 bbox
  contract stated explicitly. Delta table in [Changes since `e806092`](#changes-since-e806092).
- **2026-12-13 — v1.** First version. Reports/votes/resolve adopted from LOW-6 (10 categories 0..9, thresholds
  3/10/25, per-category TTL, `no > yes + 1` expiry, 3 reports/600 s, 1 vote/report); the 5-category enum from
  CONTRACT v0 and the `note`/`photo`/`severity`/coarse-position DTO marked SUPERSEDED; announcements frozen to
  BCAST `0x01`/`0x02` with the SPEC §7.1 preimage (worked example verified against SPEC §7.2 `src_id`);
  `/device/v1` = LOW-6 §6 sync under the v0 namespace; `/org/v1` desk surface pinned with v0 routes and open
  shapes; heat delegated to UPLINK-API v1.1; desk screens inventoried; task table with ownership; explicit
  NOT-in-v1 list; open questions separated from the frozen text.
