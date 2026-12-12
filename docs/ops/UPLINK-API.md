# Hosted LinkUp uplink API — frozen contract (v1)

Status: **FROZEN v1 — approved by the human lead.** Supersedes `v0-draft` (BLOCKED) for task `00b75ebd`.
Owner of this document: `ania-opencode`. Task: `ac613561` (UPLINK-CONTRACT-v1).

Canonical host: **`https://linkup.zuik.us.to`**
Retired name: `uplink.zuik.us.to` (does not resolve; never use it again in code, docs, builds or tickets).

This document is the contract, not a proposal. It records **only** what `server/heatmap/server.mjs` actually
serves, with every number cross-checked against `docs/spec/HEAT.md`, `docs/spec/RADAR-3.md` and the measured
host state in §2. Nothing here is invented: if the code does not serve it, it is not in the endpoint table.

---

## 0. Approval

| Field | Value |
|---|---|
| Decision owner (human lead) | **teodor** |
| Date | **2026-12-13** |
| Directive | `ac613561` — UPLINK-CONTRACT-v1: freeze the hosted backend contract with the human-lead approval |
| Decision | `https://linkup.zuik.us.to` **is** the LinkUp cloud backend for (a) the crowd heatmap and (b) the NET-LOC blind mailbox |
| Supersedes | the `BLOCKED` verdict recorded for task `00b75ebd` (draft `docs/ops/UPLINK-API.md` v0-draft) |
| Host frozen as | `https://linkup.zuik.us.to` (canonical, Cloudflare-proxied, HTTPS only) |
| Name retired | `uplink.zuik.us.to` |

What this approval covers:

1. The **host name and role**: `linkup.zuik.us.to` is the single approved uplink origin for `/health`, `/crowd`,
   `/heatmap`, `/organizer`, `/loc/{mailbox}` — no other public host, no secondary name.
2. The **endpoint set, methods, DTOs, error schemas, signature preimages, auth model and the TTL/rate/retention
   numbers** frozen in §4–§9 of this document.
3. The **privacy invariants** in §10 and the **client/offline policy** in §11.
4. The **reference implementation of record**: `server/heatmap/server.mjs` (HEAT-1) on the revision that carries
   this document. A hosted deployment MUST match this contract; deviations require a new reviewed version.

What stays **open** (explicitly *not* approved by this decision — see §13):

1. **Device attestation** — Apple App Attest (iOS) / Google Play Integrity (Android) on `POST /crowd` **before
   public exposure** of the aggregator.
2. **Origin TLS + vhost install** on the Proxmox host (CT100): the origin, the certificate and the route to the
   Node process are an operator action, not part of this document (`docs/ops/DEPLOY.md`,
   `deploy/uplink/RUNBOOK.md`).
3. **Secret provisioning and rotation** — `HEAT_SIGNING_SEED_HEX`, `HEAT_SIGNING_KEY_ID`, `HEAT_ORGANIZER_TOKEN`
   from an external secret store, plus the public-key provisioning gap in §13.3.
4. **Client enablement** — turning NET/HEAT sync on (base URL + flags) is a separate reviewed client change; the
   shipped build stays OFF (§11).

Approval of this document does **not** approve deployment, does not approve client enablement, and does not
authorize publishing the host as production-ready.

---

## 1. Scope

In scope: the HTTPS JSON surface of the LinkUp uplink backend and the client rules for using it.

Out of scope (and NOT part of this contract):

- The BLE wire protocol. That is `docs/SPEC.md`; `HEAT`/`NET` frames are carried over BLE unchanged.
- The organizer desk web UI at `https://linkup.zuik.us.to/`. It is a **static prototype** with fictional local
  data and a mock announcement gateway (§2). It is *not* an API and must never be treated as a data service.
- Any endpoint not in §4. `GET /api/health`, `/announcements`, `/crowd` as a read, websockets, GraphQL, SSE,
  file uploads and push notifications **do not exist** and MUST NOT be added to a client on the assumption that
  the host has them.

---

## 2. Measured host state (2026-12-13, 01:08–01:10 EET / 2026-12-12 23:08 UTC)

Measured from the development workstation with `curl` + `dig` over the public internet. This is what is true
**now**, and it is deliberately included so no reader mistakes the frozen contract for a deployed service.

| Check | Result |
|---|---|
| `dig linkup.zuik.us.to A` | `NOERROR`, A `104.21.53.77`, `172.67.210.100`; AAAA `2606:4700:3031::ac43:d264`, `2606:4700:3035::6815:354d` (Cloudflare) |
| `dig uplink.zuik.us.to A` | **`NXDOMAIN`**, `ANSWER: 0` — the old name is gone |
| `HEAD https://linkup.zuik.us.to/` | **`HTTP/2 200`**, `content-type: text/html`, `server: cloudflare`, `cf-cache-status: DYNAMIC`, `last-modified: Sat, 12 Dec 2026 20:17:38 GMT` |
| `GET https://linkup.zuik.us.to/` body | 6389 B static HTML, title `LinkUp · Organizer desk`; markers: `LOCAL PROTOTYPE`, `LOCAL DEMO`, `MOCK GATEWAY`, footer `LINKUP ORGANIZER PROTOTYPE` / `state saved only in this browser` |
| `GET https://linkup.zuik.us.to/styles.css` | `200`, `text/css`, 10246 B — confirms a plain static site (no JSON, no API) |
| `GET https://linkup.zuik.us.to/health` | **`404`**, `text/html;charset=utf-8` |
| `GET https://linkup.zuik.us.to/api/health` | **`404`**, `text/html` |
| `GET https://linkup.zuik.us.to/heatmap` | **`404`**, `text/html;charset=utf-8` |
| `GET https://linkup.zuik.us.to/crowd` | **`404`**, `text/html;charset=utf-8` |
| `GET https://linkup.zuik.us.to/announcements` | **`404`**, `text/html;charset=utf-8` |
| TLS from the edge | `ssl_verify_result = 0` (valid certificate chain, no Cloudflare 526 anymore) |

Consequences, stated plainly:

1. The uplink **API is not served on the host yet**. The origin currently answers `/` with the organizer-desk
   prototype and returns Cloudflare/origin `404` for every API path. No endpoint in §4 can be exercised against
   `https://linkup.zuik.us.to` today.
2. `linkup.zuik.us.to` is nonetheless the **frozen canonical host**: the contract binds to that name, and the
   operator action in §13.2 makes the reference server answer there. Clients keep NET/HEAT **OFF** in the shipped
   build until that install is verified and the client change is approved (§11).
3. `uplink.zuik.us.to` is retired: `NXDOMAIN`, no A/AAAA, no CNAME fallback. Any string match for `uplink.zuik`
   in a build config, fixture, test or document is a bug.

---

## 3. Common transport rules

Frozen for every endpoint in §4:

| Rule | Value |
|---|---|
| Scheme | HTTPS only. Cleartext `http://` MUST NOT be used; clients MUST NOT downgrade. |
| Base URL | Supplied by **build config**, never hard-coded in app logic (§11.4). Paths are appended verbatim to the base URL. |
| Request bodies | `application/json; charset=utf-8`, UTF-8, exactly the fields listed per endpoint (no extra keys on `/loc`). |
| Response bodies | JSON with `content-type: application/json; charset=utf-8` for every non-empty response. |
| Cache | Every JSON response carries `cache-control: no-store`. Clients MUST NOT cache API responses. |
| CORS (reference server) | `access-control-allow-origin: *`; preflight `OPTIONS *` → `204` with `access-control-allow-methods: GET,POST,PUT,OPTIONS`, `access-control-allow-headers: content-type`, `access-control-max-age: 600`. |
| Body cap, generic routes | **4096 bytes**. Measured boundary: a 4096 B body is read; a **4097 B** body closes the connection (`fetch` reports a connection error, **no** JSON error is returned). |
| Body cap, `PUT /loc/{mailbox}` | **2048 bytes**. Measured boundary: 2048 B read; **2049 B** closes the connection. |
| Empty body | `400 { "error": "empty_body" }` on endpoints that require a body. |
| Malformed JSON | `400 { "error": "invalid_json" }`. |
| Unknown path | `404 { "error": "not_found" }`. No HTML error pages from the API. |
| Wrong method on `/loc/{mailbox}` | `405 { "error": "method_not_allowed" }`. |
| Wrong method elsewhere | Falls through to `404 { "error": "not_found" }` (e.g. `GET /crowd`, `POST /heatmap`, `POST /health`). |
| Internal failure | `500 { "error": "internal" }` (no stack traces, no details). |
| State | RAM only. No database, no disk, no analytics, no access log containing IP + mailbox. |
| Error envelope | Always a flat object with a single lowercase snake_case string key `error`. Never HTML, never a nested error object. |

Because the body caps are enforced by **closing the socket**, a client that sends an oversized body sees a
transport failure rather than a `400`. Clients MUST stay well under the caps (the largest valid body, a
`/loc` PUT with full-length base64url fields, is 121 B measured; see §6.5).

---

## 4. Endpoint table (frozen — nothing else is public)

| # | Method | Path | Purpose | Auth | Success | Body cap |
|---:|---|---|---|---|---|---|
| 1 | `GET` | `/health` | liveness + config echo | none | `200` JSON | — |
| 2 | `POST` | `/crowd` | crowd uplink (signed, anonymous) | Ed25519 signature per install | `204` empty | 4096 B |
| 3 | `GET` | `/heatmap` | signed crowd snapshot | none (payload is signed) | `200` JSON | — |
| 4 | `POST` | `/organizer` | manual zone override | `Authorization: Bearer <HEAT_ORGANIZER_TOKEN>` | `204` empty | 4096 B |
| 5 | `PUT` | `/loc/{mailbox}` | NET-LOC blind mailbox write | none (opaque mailbox id) | `204` empty | 2048 B |
| 6 | `GET` | `/loc/{mailbox}` | NET-LOC blind mailbox read | none (opaque mailbox id) | `200` JSON / `404` | — |
| 7 | `OPTIONS` | `*` | CORS preflight | none | `204` empty | — |

There is no `/api/health`, no `/announcements`, no `DELETE`/`PATCH` anywhere, and no read model for `/crowd`.
`POST /organizer` is an admin surface and MUST NOT be exposed publicly without the token being set from a secret
store; when no token is configured it answers `403 { "error": "organizer_disabled" }` (measured).

---

## 5. `GET /health`

```
GET /health → 200 {"ok":true,"zone_count":32,"key_id":1,"reemit_sec":90}
```

- Measured verbatim. Field meaning: `ok` always `true` (the process is answering); `zone_count` from
  `fixtures/map/heat_zones.json` (**32** for Nibiru, allowed range `1..64`); `key_id` = the signing key id in use
  (default **1**, allowed `1..8`); `reemit_sec` = snapshot cache/re-emit interval (**90**).
- This is the only health path. It is unauthenticated and returns no build id, no version string, no host name.
- `POST /health`, `GET /api/health` → `404 {"error":"not_found"}` (measured).

---

## 6. DTOs

### 6.1 `POST /crowd` request

```json
{
  "zone_id": 0,
  "level": 3,
  "people_range_bucket": 3,
  "window_end": 1797099990,
  "install_pubkey": "<64 lowercase hex = 32 B Ed25519>",
  "sig": "<128 lowercase hex = 64 B Ed25519>"
}
```

| Field | Type | Range / rule |
|---|---|---|
| `zone_id` | `u8` int | `0..zone_count-1` (**0..31**) |
| `level` | `u8` int | `0..4` (`0=Quiet`, `1=Easy`, `2=Busy`, `3=Crowded`, `4=Packed`) |
| `people_range_bucket` | `u8` int | `0..4`, or **`255`** = unavailable/omitted (`0:<25`, `1:25–99`, `2:100–299`, `3:300–999`, `4:1000+`) |
| `window_end` | `u32` BE int | end of the phone's 2-min CAL-1 window; accepted iff `now-180 <= window_end <= now+60` |
| `install_pubkey` | 64 hex | anonymous per-install Ed25519 public key (LOW-6 `AnonymousReportKey`), distinct from identity keys; `SHA-256(pk)[0..8]` must not be all-`00`/all-`ff` |
| `sig` | 128 hex | Ed25519 (RFC 8032, pure, no prehash) over the preimage in §6.2 |

Forbidden in the body (must never be sent): username, `user_id`, coordinates, device model, BLE addresses,
`install_pubkey`-independent identifiers, or any extra field.

### 6.2 `POST /crowd` canonical signature preimage — **56 bytes**, big-endian

| Offset | Size | Type | Field |
|---:|---:|---|---|
| 0 | 17 | ASCII | `"linkup-heat-up-v1"` |
| 17 | 1 | `u8` | `zone_id` |
| 18 | 1 | `u8` | `level` |
| 19 | 1 | `u8` | `people_range_bucket` |
| 20 | 4 | `u32` BE | `window_end` |
| 24 | 32 | raw bytes | `install_pubkey` |

Sign the preimage, never the JSON. JSON key order, whitespace and number formatting are irrelevant to the
signature and MUST NOT be canonicalised by any implementation.

### 6.3 `GET /heatmap` response

```json
{
  "version": 1,
  "snapshot_at": 1797100000,
  "ttl_sec": 300,
  "reemit_sec": 90,
  "zone_count": 32,
  "frame_hex": "<lowercase hex of the exact hop-0 signed BCAST 0x06 frame>",
  "frame_b64": "<base64 of the identical bytes>"
}
```

- Keys in this exact set (measured); `frame_b64` equals `base64(frame_hex)` (measured `true`).
- Measured frame at hop 0 for 32 zones: **126 bytes** (`38 B` header + `0` hop trace + `24 B` payload +
  `64 B` signature); `payload_len = 8 + ceil(zone_count/2) = 24`.
- Frame header/payload per `docs/spec/HEAT.md` §5: `type 0x03`, `kind 0x06`, `ver 0x01`, `ttl_sec 300`,
  `key_id 1..8`, 4 bits/zone (`0x0F` = unknown), `snapshot_at` == header `created_at`.
- Clients MUST verify the Ed25519 signature through the **same decode path and `org_keys.json` table as BLE**
  before using any level, and MUST reject `key_id 0`, `src_id` mismatch, expired/future frames.
- A verified frame MAY be injected into the BLE outbound queue at `hop_count = 0` with the signature unchanged,
  so offline phones receive it over BLE (1–2 hops).
- The response is a **signed snapshot**, not a live count: it is cached for `reemit_sec` (90 s) and re-signed with
  a fresh `msg_id` when the cache expires (§9).

### 6.4 `POST /organizer` request

```json
{ "zone_id": 3, "level": 4, "updated_at": 1797100000 }
```

| Field | Type | Rule |
|---|---|---|
| `zone_id` | int | `0..31`, else `400 {"error":"invalid_zone"}` |
| `level` | int or `null` | `0..4`, or `null` to clear, else `400 {"error":"invalid_level"}` |
| `updated_at` | `u32` int, optional | defaults to server `now`; fresh override requires `updated_at <= now+60` and `now - updated_at < 900` |

A fresh override **wins in the next signed snapshot** even when crowdsourced reporters are fewer than 3
(HEAT §4 step 1). Implementation detail that matters to clients: setting an override invalidates the cached
snapshot, so the next `GET /heatmap` reflects it immediately (measured: `zone 3 = 4` after `POST /organizer`).

### 6.5 `PUT`/`GET /loc/{mailbox}` — NET-LOC blind mailbox

```
path:  /loc/{mailbox}          mailbox = exactly 32 lowercase hex chars ([0-9a-f]{32}), else 404
body:  {"v":1,"mid":"<16 lowercase hex>","ts":<u32>,"n":"<unpadded b64url, 12 B>","c":"<unpadded b64url, 32 B>"}
```

- **Exactly five keys** `c, mid, n, ts, v` — no `src_id`, no `dst_id`, no extras. A typical body is **121 bytes**
  (measured); the cap is 2048.
- `v` MUST be `1`. `mid` is the `LOC` `msg_id` (16 hex). `ts` is the `LOC` `created_at` (u32 seconds).
  `n` is the 12-byte nonce, `c` is `ciphertext‖tag` (32 B) — base64url **unpadded and canonical** (the server
  re-encodes and compares, so padding or non-canonical encodings are rejected).
- `PUT` → `204` empty; body kept as the **latest** value for that mailbox; `GET` → `200` with the identical body,
  or `404 { "error": "not_found" }` when empty/expired.
- Methods other than `PUT`/`GET` on a valid mailbox path → `405 { "error": "method_not_allowed" }` (measured
  with `DELETE`). A path that is not exactly 32 lowercase hex → `404 { "error": "not_found" }` (measured with
  `not-a-mailbox`, a short path, and uppercase hex).
- `ts` accepted iff `|ts - now| <= 300`; outside → `400 { "error": "ts_out_of_range" }` (measured `-301` and
  `+301` rejected, `+299` accepted).
- Mailbox derivation, `K_send`, the reconstructed `LOC` header as AAD, and `seq` counters are `docs/spec/RADAR-3.md`
  §NET.1/§NET.3 and are **unchanged** by this document. The server cannot read the ciphertext and cannot verify it:
  it is a blind mailbox.

---

## 7. Error schema (frozen reason codes)

Every error is `{"error":"<reason>"}` with an HTTP status. Nothing else is returned.

| Status | Endpoint | `error` values | Cause |
|---|---|---|---|
| `400` | `POST /crowd`, `POST /organizer` | `empty_body`, `invalid_json` | body layer (an **oversized** body is not an error code: the server closes the connection, §3) |
| `400` | `POST /crowd` | `invalid_zone`, `invalid_level`, `invalid_bucket`, `invalid_window_end`, `window_out_of_range`, `invalid_pubkey`, `invalid_signature`, `src_id_reserved`, `bad_signature` | uplink verification (`core/heatmap/heatmap.mjs`) |
| `400` | `POST /organizer` | `invalid_zone`, `invalid_level` | override validation |
| `400` | `PUT /loc/{mailbox}` | `body_type`, `body_keys`, `version`, `mid`, `ts`, `nonce`, `ciphertext`, `ts_out_of_range` | mailbox body validation |
| `403` | `POST /organizer` | `organizer_disabled` (`HEAT_ORGANIZER_TOKEN` unset) · `forbidden` (missing/wrong bearer) | auth |
| `404` | any | `not_found` | unknown path, unknown/expired mailbox, non-mailbox `/loc` path, wrong method on a non-`/loc` route |
| `405` | `/loc/{mailbox}` | `method_not_allowed` | method other than `GET`/`PUT` |
| `429` | `POST /crowd` | `rate_limited` | > 1 accepted report per install per 60 s |
| `429` | `/loc/{mailbox}` | `rate_limited` | > 120 `/loc` requests per minute per client IP |
| `500` | any | `internal` | unexpected server failure |

Clients MUST treat an unknown `error` string as a generic failure for that endpoint (never retry-storm, never
surface raw strings in the UI) and MUST NOT interpret a `404` on `/loc` as an error worth logging at warning level
(an empty mailbox is the normal case).

---

## 8. Auth model

- **No accounts, no cookies, no sessions, no API keys for clients.** A client is identified only by the anonymous
  per-install Ed25519 key it uses to sign `POST /crowd`.
- `POST /crowd` — *self-authenticating*: the Ed25519 signature over the §6.2 preimage must verify against
  `install_pubkey`. There is no server-side allow-list. Anti-Sybil is aggregation-side (§9, §10).
- `GET /health`, `GET /heatmap` — unauthenticated reads. `/heatmap` integrity comes from the Ed25519 snapshot
  signature, not from transport auth.
- `PUT`/`GET /loc/{mailbox}` — **intentionally unauthenticated**: knowing the rotating mailbox id *is* the
  capability. Anyone who knows it can read or overwrite one blob for ≤ 120 s. A junk PUT can only damage one
  mailbox for ≤ 120 s, and only for someone who already knows the id.
- `POST /organizer` — bearer token from `HEAT_ORGANIZER_TOKEN` (secret store, constant-time compare). Unset token
  ⇒ endpoint disabled (`403 organizer_disabled`). This is an **admin surface**: it MUST NOT be exposed without
  the secret being configured, rotated and documented.
- Signing keys: server signs snapshots with `HEAT_SIGNING_SEED_HEX` + `HEAT_SIGNING_KEY_ID`. The repo carries
  **public keys only** (`ios/LinkUp/Resources/org_keys.json`, `android/app/src/main/assets/org_keys.json`). The
  fallback seed in the reference server is the public RFC 8032 demo key — never valid for production data.

---

## 9. TTL / rate / retention (frozen numbers)

All values verified in code (`server/heatmap/server.mjs`, `core/heatmap/heatmap.mjs`, `core/netloc/netloc.mjs`)
and re-measured on a locally started reference server (§12.2).

| # | Quantity | Frozen value | Where |
|---:|---|---|---|
| 1 | Heatmap frame TTL (`ttl_sec`) | **300 s** | `HEAT_CONSTANTS.ttlSec` |
| 2 | Snapshot re-emit / cache interval (`reemit_sec`) | **90 s** | `HEAT_CONSTANTS.reemitSec` |
| 3 | Crowdsourced aggregation window | **180 s** (3 min) | `HEAT_CONSTANTS.windowSec` |
| 4 | Uplink `window_end` acceptance | `[now-180, now+60]` | HEAT §3.1 |
| 5 | Clock-skew tolerance (forward) | **+60 s** | `HEAT_CONSTANTS.maxClockSkewSec` |
| 6 | Per-install uplink rate limit | **1 accepted report / 60 s / `install_pubkey`** | `HEAT_CONSTANTS.rateLimitSec` |
| 7 | Minimum distinct reporters to publish a level | **3** | `core/heatmap` |
| 8 | Minimum distinct IP prefixes per zone | **2** | `HEAT_CONSTANTS.minDistinctPrefixes` |
| 9 | Max reporters per IP prefix per zone per window | **2** (IPv4 `/24`, IPv6 `/48`) | `maxReportersPerPrefixPerZone` |
| 10 | Organizer override freshness | `now - updated_at < 900` **and** `updated_at <= now+60` | `organizerFreshSec` |
| 11 | MAD outlier tolerance | `tol = max(1.0, 2*MAD)`, inliers must be `>= 3` | HEAT §4 |
| 12 | `/loc` mailbox retention (latest body only) | **120 s**, RAM only | `LOC_TTL_MS` |
| 13 | `/loc` `ts` acceptance | `±300 s` | `server.mjs` |
| 14 | `/loc` rate limit | **120 requests / 60 s / client IP** | `LOC_RATE_LIMIT`, measured `#121` → `429` |
| 15 | Mailbox id rotation (epoch) | **900 s** (15 min) | `NETLOC.epochSec` |
| 16 | Reader epoch grace (previous epoch) | **120 s** into a new epoch | `NETLOC.epochGraceSec` |
| 17 | NET PUT interval per mailbox | **15 s** | `NETLOC.putIntervalSec` |
| 18 | NET GET interval, radar open | **15 s** | `NETLOC.getIntervalSec` |
| 19 | NET GET interval, radar closed + sharing ON | **60 s** | `NETLOC.reqPollIntervalSec` |
| 20 | `FLAG_REQ` answer window | **60 s** | `NETLOC.reqWindowSec` |
| 21 | `LOC` header `ttl_sec` inside NET AAD | **60 s** | `NETLOC.headerTtlSec` |
| 22 | Retention model | **RAM only**, no disk, no DB, no analytics; restart loses every mailbox, aggregate and override | `server.mjs` |
| 23 | Zones | **32** (`zone_count`), allowed `1..64` | `fixtures/map/heat_zones.json` |
| 24 | Hop limit for relayed frames | `max_hops = 2` | HEAT §5 |

Restart semantics are part of the contract: after a restart, `/loc` mailboxes are gone (≤ 120 s of data, by
design), crowd aggregates restart empty (levels revert to `unknown` until 3 distinct reporters re-appear), and
organizer overrides are lost. Clients MUST tolerate `404` on `/loc` and `0x0F` on `/heatmap` without error UI.

---

## 10. Privacy invariants (non-negotiable)

1. **Zero PII on `/crowd`.** No username, `user_id`, identity key, coordinates, device model or BLE address.
   Only the §6.1 fields. `install_pubkey` is an anonymous per-install key that cannot be linked to a paired chat
   identity by the server.
2. **No IP + mailbox logging.** The server keeps no access log, and specifically never a log entry pairing a client
   IP with a mailbox id. `/loc` state is an in-RAM map keyed by mailbox only.
3. **Raw IPs are never stored.** For Sybil accounting the server uses an **ephemeral, per-process salted HMAC**
   (`HMAC-SHA256(ephemeral_salt, ipv4/24 | ipv6/48)` truncated to 8 bytes); the raw address is not persisted,
   logged, or returned. The salt is regenerated on start.
4. **Blind mailbox.** `/loc` bodies are opaque `nonce‖ciphertext‖tag`; the server cannot derive a user, a friend
   pair, coordinates, or a key. Mailbox ids rotate every 900 s, so the server cannot link epochs together.
5. **Documented residual linkage.** Within one epoch, a client's own requests share a source IP; that correlation is
   accepted and documented (`docs/spec/RADAR-3.md` §NET.1) and mitigated by "NET only when BLE is not in range".
6. **Snapshot authenticity.** A `/heatmap` frame is only usable after Ed25519 verification against
   `org_keys.json`; `key_id 0` is rejected, so an attacker without a preloaded organizer/server key cannot forge a
   heatmap.
7. **No third-party analytics, no tracking pixels, no fingerprinting** on any endpoint, including `/health`.
8. **Privacy review before public exposure** includes device attestation (§13.1): the IP-prefix rules alone can be
   bypassed by a key farm on diverse NATs.

---

## 11. Client policy (unchanged and frozen)

1. **NET and HEAT sync are OFF in the shipped build.** iOS: `NetLoc.netLocEnabled = false` and
   `LinkUpNetLocBaseURL = ""` (`ios/project.yml`). Android: `NetLocClient.Config(enabled = false, baseUrl = "")`
   (`LinkUpBleService.kt`). Enabling either is a separate reviewed client change gated on §13.
2. **Offline-first is inviolable.** BLE discovery, pairing, radar, relay, chat and the map MUST work fully with no
   network, no NET traffic, no DNS and no retries that can block the BLE path. NET/HEAT only add.
3. **No background network.** No NET or HEAT request while the app is in the background
   (`appForeground = false` → `reason: background`). No wake-ups, no background fetch, no push.
4. **Base URL comes from build config**, never from a hard-coded literal in logic and never from user input:
   - iOS: Info.plist key `LinkUpNetLocBaseURL` (generated from `ios/project.yml`), default empty.
   - Android: `NetLocClient.Config.baseUrl`, default empty. A `BuildConfig` field does not exist yet; adding one
     is part of the client-enablement change (§13.4), not of this document.
   The frozen value once enabled is `https://linkup.zuik.us.to` — with no trailing path, no `/api`, no port.
5. **Cadence** (no faster): `/loc` PUT ≤ 1 per **15 s** per mailbox; GET ≤ 1 per **15 s** (radar open) or **60 s**
   (radar closed, sharing ON); `POST /crowd` ≥ 60 s apart; `GET /heatmap` no faster than ~90 s (the server cache
   interval) and never in a tight loop.
6. **Skip unchanged bodies.** A `/loc` GET whose `mid` equals the cached `last_net_mid` for that friend is dropped
   **before** AEAD open, so 15 s polling of a 120 s blob never trips the replay check.
7. **`FLAG_STOP` overwrites the mailbox immediately** to erase coordinates rather than waiting for the 120 s TTL.
8. **NET only when BLE is not in range** for that friend (seen ≤ 60 s ago ⇒ BLE only, no NET), which keeps server
   exposure minimal.
9. **Tolerate the contract's failure modes**: `404` on `/loc` = empty mailbox (normal), `0x0F` on `/heatmap` =
   not enough reporters (normal), `429` = back off (never retry immediately), transport error on an oversized body =
   client bug.
10. **No new endpoints.** Clients MUST NOT call anything outside §4, including `/api/health` and `/announcements`.

---

## 12. Verification performed for this freeze

### 12.1 Live host (public internet, 2026-12-13)

```
$ dig linkup.zuik.us.to A     → NOERROR, A 104.21.53.77 / 172.67.210.100, AAAA 2606:4700:3031::ac43:d264
$ dig uplink.zuik.us.to A     → NXDOMAIN, ANSWER: 0
$ curl -I https://linkup.zuik.us.to/
  HTTP/2 200 · content-type: text/html · server: cloudflare · last-modified: Sat, 12 Dec 2026 20:17:38 GMT
$ curl https://linkup.zuik.us.to/            → 200 · 6389 B · "LOCAL PROTOTYPE" / "LOCAL DEMO" / "MOCK GATEWAY"
$ curl https://linkup.zuik.us.to/health      → 404 · text/html;charset=utf-8
$ curl https://linkup.zuik.us.to/api/health  → 404 · text/html
$ curl https://linkup.zuik.us.to/heatmap     → 404 · text/html;charset=utf-8
$ curl https://linkup.zuik.us.to/crowd       → 404 · text/html;charset=utf-8
$ curl https://linkup.zuik.us.to/announcements → 404 · text/html;charset=utf-8
```

### 12.2 Reference server, started locally on the revision of this document

`server/heatmap/server.test.mjs` **cannot start on `origin/main`**: `ios/LinkUp/Resources/org_keys.json` is `[]`
since AUDIT-1 (`12c9070`), so `createHeatServer` throws
`signing key does not match org_keys.json key_id=1` and the suite fails `0 pass / 1 fail` (reproduced). The
contract numbers were therefore measured with a scratch harness (outside this repo) that passes a temporary
`orgKeysPath` holding the demo public key for `key_id 1`, and drives the **real** `createHeatServer`:

```
GET /health                                  → 200 {"ok":true,"zone_count":32,"key_id":1,"reemit_sec":90}
GET /api/health                              → 404 {"error":"not_found"}
GET /nope                                    → 404 {"error":"not_found"}
OPTIONS /health                              → 204 allow-origin=* methods=GET,POST,PUT,OPTIONS
POST /crowd #1                               → 204
POST /crowd #2 same pubkey                   → 429 {"error":"rate_limited"}
POST /crowd bad sig                          → 400 {"error":"bad_signature"}
POST /crowd zone 32                          → 400 {"error":"invalid_zone"}
POST /crowd window_end now-181               → 400 {"error":"window_out_of_range"}
POST /crowd empty body                       → 400 {"error":"empty_body"}
POST /crowd non-JSON                         → 400 {"error":"invalid_json"}
POST /organizer (token unset)                → 403 {"error":"organizer_disabled"}
POST /organizer (no/wrong bearer)            → 403 {"error":"forbidden"}
POST /organizer bad zone / bad level         → 400 {"error":"invalid_zone"} / 400 {"error":"invalid_level"}
POST /organizer level 4 for zone 3           → 204   → next GET /heatmap decodes zone 3 = 4
GET /heatmap                                 → 200 keys version,snapshot_at,ttl_sec,reemit_sec,zone_count,frame_hex,frame_b64
                                               ttl_sec/reemit_sec/zone_count = 300/90/32 · frame 126 B · frame_b64 == b64(frame_hex)
                                               decode ok=true kind=6 ttl=300 levels=32 · cache-control: no-store
POST /heatmap                                → 404 {"error":"not_found"}
GET /loc/{mailbox} (empty)                   → 404 {"error":"not_found"}
PUT /loc/{mailbox}                           → 204 → GET → 200 identical body (121 B)
PUT again (new mid)                          → 204 → GET → only the latest body
PUT /loc ts now-301 / now+301                → 400 {"error":"ts_out_of_range"}   (now+299 → 204)
DELETE /loc/{mailbox}                        → 405 {"error":"method_not_allowed"}
PUT /loc/not-a-mailbox · /loc/abcd · UPPERHEX→ 404 {"error":"not_found"}
GET /loc after 119 s / after 121 s           → 200 / 404        (TTL 120 s)
POST /crowd body 4096 B / 4097 B             → read (400 invalid_zone) / connection closed
PUT  /loc body 2048 B / 2049 B               → read (400 ciphertext)  / connection closed
/loc rate limit (fresh window)               → first 429 at request #121
3 signed reporters, zone 5, ONE IP prefix    → frame level = unknown (0x0F)   [Sybil rule, §10.8 + §13.5]
cf-connecting-ip header sent                 → ignored (rate/prefix key = socket peer address)
```

### 12.3 Files cross-checked (no wire change made)

`server/heatmap/server.mjs` · `server/heatmap/README.md` · `core/heatmap/heatmap.mjs` (constants + `verifyUplink` +
frame codec) · `core/netloc/netloc.mjs` (NETLOC constants) · `fixtures/map/heat_zones.json` (32 zones) ·
`docs/spec/HEAT.md` §3/§4/§5/§6/§7 · `docs/spec/RADAR-3.md` §NET.1–§NET.5 · `ios/project.yml`,
`ios/LinkUp/Signal/NetLoc.swift`, `android/.../NetLocClient.kt` (base-URL build config).

---

## 13. Open items (not covered by this approval)

1. **Device attestation before public exposure.** App Attest (iOS) + Play Integrity (Android) verification on
   `POST /crowd` remains a human-lead decision (`docs/spec/HEAT.md` §7.1/§8.4). Until it lands, the aggregator
   should not be advertised publicly, because the IP-prefix rules can be defeated by a key farm on diverse NATs.
2. **Origin TLS + vhost install (operator action).** The host currently serves only the static prototype (§2). The
   reference server must be installed behind a vhost for `linkup.zuik.us.to` with Full (strict) origin TLS and a
   route to the Node process, then verified with `GET /health` → `200` through Cloudflare. Procedure:
   `deploy/uplink/RUNBOOK.md`, summarised in `docs/ops/DEPLOY.md`. This workstation has **no LAN route** to the
   Proxmox host, so the install is performed by the operator, not from here.
3. **Server-key provisioning gap (blocking for `/heatmap`).** `ios/LinkUp/Resources/org_keys.json` and
   `android/app/src/main/assets/org_keys.json` are `[]`, and the reference server refuses to start unless the
   deployed `key_id` public key is present, so `GET /heatmap` frames cannot be verified by a shipped client today.
   The deployment MUST provision the server key pair from secrets and publish **only** the public key in both
   `org_keys.json` files through a reviewed change. Until then the hosted `/heatmap` is unusable even when served.
4. **Client enablement change (separate review).** Set `NetLoc.netLocEnabled`/`LinkUpNetLocBaseURL` (iOS) and a
   `BuildConfig`-backed `NetLocClient.Config` (Android, field does not exist yet) to the frozen host, plus
   HEAT-sync flags. Gated on items 1–3 and on a passing reference-server run.
5. **Client-IP visibility behind the proxy (must be decided at install).** The reference server derives both the
   `/loc` rate-limit key and the Sybil IP-prefix key from the **socket peer address** and ignores
   `CF-Connecting-IP`/`X-Forwarded-For` (measured). Behind a local reverse proxy every client collapses to
   `127.0.0.1`: the two limits then behave as one global bucket and every zone publishes `unknown` (measured with
   3 reporters from one prefix). The install MUST therefore preserve the real source address (e.g. transparent
   proxying / source-NAT preservation at the vhost) **or** land a reviewed server change that consumes a trusted
   forwarded-IP header. This is not a wire change: paths, bodies and status codes stay exactly as frozen here.
6. **Rate limiting at the edge.** Decide whether Cloudflare also enforces limits (in front of the origin) for
   `/crowd` and `/loc`; the origin limits in §9 stay authoritative either way.
7. **CORS decision.** The reference server emits `access-control-allow-origin: *`. Allowing any web origin is
   acceptable for the opaque `/loc` mailbox and the signed `/heatmap`, but the hosted surface should still record
   the decision (and `/organizer` must never be reachable from a browser origin).
8. **Secret rotation runbook.** Rotation cadence and procedure for `HEAT_SIGNING_SEED_HEX` /
   `HEAT_ORGANIZER_TOKEN`, including how clients learn the new organizer public key (`org_keys.json` ships with the
   app), belong to the operator runbook.
9. **Monitoring.** RAM-only state means a silent restart looks like "everything unknown". Add an external
   `/health` probe and a `zone_count`/`reemit_sec` sanity check; no endpoint may be added for telemetry.

---

## 14. References

- `docs/spec/HEAT.md` §3 (uplink body, 56-byte preimage, 60 s rate), §4 (aggregation), §5 (frame), §6 (`GET /heatmap`),
  §7 (privacy + Sybil), §8 (open decisions — hosting resolved by this document).
- `docs/spec/RADAR-3.md` §NET.1 (mailbox derivation), §NET.2 (HTTP contract), §NET.3 (`LOC` without header),
  §NET.4 (client policy), §NET.5 (limits).
- `server/heatmap/server.mjs`, `server/heatmap/README.md`, `server/heatmap/server.test.mjs`,
  `core/heatmap/heatmap.mjs`, `core/netloc/netloc.mjs`, `fixtures/map/heat_zones.json`.
- `docs/ops/DEPLOY.md` (operator summary) and `deploy/uplink/RUNBOOK.md` (deployment procedure).
- Tasks: `ac613561` (this freeze), `00b75ebd` (superseded BLOCKED draft), `6ba15da4` (HEAT-1 server),
  `7bab3c55` (NET-LOC client), `19ef0112`/`#4891` (deployment inspection).

## Changelog

- **2026-12-13 — v1 (frozen).** Recovered the v0-draft (`origin/docs/uplink-api-contract`, 196 lines, `BLOCKED`)
  and upgraded it: canonical host fixed to `https://linkup.zuik.us.to` after human-lead approval (`teodor`,
  directive `ac613561`); host state re-measured (`/` = 200 static prototype, all API paths 404, `uplink.zuik.us.to`
  = `NXDOMAIN`); endpoint table, DTOs, error codes, preimage, auth, TTL/rate/retention and privacy invariants
  frozen and re-measured against running code (§12); open items restated (§13). Docs only — no wire change.
- 2026-12-12 — v0-draft. Measured `uplink.zuik.us.to` returning Cloudflare `526` (no origin vhost); verdict
  `BLOCKED`. Superseded by v1.
