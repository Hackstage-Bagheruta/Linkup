# Hosted LinkUp uplink API — frozen contract (v1.1)

Status: **FROZEN v1 — approved by the human lead.** Supersedes `v0-draft` (BLOCKED) for task `00b75ebd`.
Owner of this document: `ania-opencode`. Task: `ac613561` (UPLINK-CONTRACT-v1).

v1.1 is the **reconciliation** of the frozen v1 text with the reference server as hardened in `b523467`
(413 body cap, `405` + `Allow`, `/health` `service` field, trusted-proxy client IP). It adds no path, no DTO
field, no preimage change and no auth change, so the v1 approval in §0 stands; it corrects three measured
statements that the hardening made stale and closes open item §13.5 in code. Every changed line is listed in the
changelog.

Canonical host: **`https://linkup.zuik.us.to`**
Retired name: `uplink.zuik.us.to` (does not resolve to any address; never use it again in code, docs, builds or tickets).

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
4. **Making the client's traffic succeed** — the build-config host and the two user opt-ins already ship (§11.1),
   so this is no longer a "flip a flag" step: it is the three blockers in §13 (host install, server public key,
   attestation). Until they land, an opted-in client sends requests that the host answers with `404` (§2).

Approval of this document does **not** approve deployment, does not put any request on the wire by itself, and does
not authorize publishing the host as production-ready.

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
| `dig uplink.zuik.us.to A` | **no address**: `NXDOMAIN` on the first lookup, `NOERROR`/`ANSWER: 0` (NODATA) on the next, `0` answers for A/AAAA/CNAME/TXT; `curl` → `Could not resolve host` |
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
   operator action in §13.2 makes the reference server answer there. Both apps already carry that host and gate every
   request on a user opt-in that defaults OFF (§11.1), so until the install lands an opted-in client simply sees
   `404`/transport errors and falls back to BLE-only behaviour.
3. `uplink.zuik.us.to` is retired: **no A/AAAA/CNAME at any measurement** (Cloudflare answers the retired label
   with `NXDOMAIN` on one lookup and `NOERROR`/`ANSWER: 0` on the next — both mean "no address"; `curl` reports
   `Could not resolve host`). Any string match for `uplink.zuik` in a build config, fixture, test or document is a
   bug.

---

## 3. Common transport rules

Frozen for every endpoint in §4:

| Rule | Value |
|---|---|
| Scheme | HTTPS only. Cleartext `http://` MUST NOT be used; clients MUST NOT downgrade. |
| Base URL | Supplied by **build config**, never hard-coded in app logic (§11.4). Paths are appended verbatim to the base URL. |
| Request bodies | `application/json; charset=utf-8`, UTF-8, exactly the fields listed per endpoint (no extra keys on `/loc`). |
| Response bodies | JSON with `content-type: application/json; charset=utf-8` and `x-content-type-options: nosniff` for every non-empty response. |
| Cache | Every JSON response carries `cache-control: no-store`. Clients MUST NOT cache API responses. |
| CORS (reference server) | `access-control-allow-origin: *`; preflight `OPTIONS *` → `204` with `access-control-allow-methods: GET,POST,PUT,OPTIONS`, `access-control-allow-headers: content-type`, `access-control-max-age: 600`. |
| Body cap, generic routes | **4096 bytes**. Measured: 4096 B is read; **4097 B** → `413 { "error": "body_too_large" }` (also for a chunked body with no `content-length`). |
| Body cap, `PUT /loc/{mailbox}` | **2048 bytes**. Measured: 2048 B is read; **2049 B** → `413 { "error": "body_too_large" }`. |
| Empty body | `400 { "error": "empty_body" }` on endpoints that require a body. |
| Malformed JSON | `400 { "error": "invalid_json" }`. |
| Unknown path | `404 { "error": "not_found" }`. No HTML error pages from the API. |
| Wrong method on a **known** path | `405 { "error": "method_not_allowed" }` with an `Allow` header: `/health` and `/heatmap` → `GET, OPTIONS`; `/crowd` and `/organizer` → `POST, OPTIONS`; `/loc/{mailbox}` → `GET, PUT, OPTIONS`. |
| Wrong method on an **unknown** path | `404 { "error": "not_found" }` (e.g. `POST /nope`, `DELETE /api/health`). |
| Internal failure | `500 { "error": "internal" }` (no stack traces, no details). |
| State | RAM only. No database, no disk, no analytics, no access log containing IP + mailbox. |
| Error envelope | Always a flat object with a single lowercase snake_case string key `error`. Never HTML, never a nested error object. |

An oversized body is a normal `413` JSON response (the earlier v1 text described a closed socket; the server now
answers `413` before reading, and drains the rest of the request). Clients MUST stay well under the caps anyway
(the largest valid body, a `/loc` PUT with full-length base64url fields, is 121 B measured; see §6.5) and MUST
treat `413` as a client bug, not as a retryable condition.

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

Methods are strict: any other method on a path in this table is `405` + `Allow` (§3), never a silent `404`.
There is no `/api/health`, no `/announcements`, no `DELETE`/`PATCH` anywhere, and no read model for `/crowd`.
`POST /organizer` is an admin surface and MUST NOT be exposed publicly without the token being set from a secret
store; when no token is configured it answers `403 { "error": "organizer_disabled" }` (measured).

---

## 5. `GET /health`

```
GET /health → 200 {"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}
```

- Measured verbatim. Field meaning: `ok` always `true` (the process is answering); `service` a fixed service tag
  (**`linkup-uplink`**, added in `b523467` so a probe can tell this API from the static desk on the same host);
  `zone_count` from `fixtures/map/heat_zones.json` (**32** for Nibiru, allowed range `1..64`); `key_id` = the
  signing key id in use (default **1**, allowed `1..8`); `reemit_sec` = snapshot cache/re-emit interval (**90**).
- This is the only health path. It is unauthenticated and returns no build id, no version string, no host name, no
  uptime, no counters.
- Clients MUST tolerate **additive** fields in this object (ignore what they do not know) and MUST NOT require an
  exact key set.
- `GET /api/health` → `404 {"error":"not_found"}`; `POST /health` → `405 {"error":"method_not_allowed"}` with
  `Allow: GET, OPTIONS` (both measured).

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
- `reemit_sec` is **envelope metadata, not signed**: the Ed25519 preimage is the 38 B frame header + payload
  (`ttl_sec` is header bytes 18–19; `reemit_sec` is not on the wire at all). It reports the interval the
  answering server actually runs on, so it always equals `/health`'s `reemit_sec`; changing `HEAT_REEMIT_SEC`
  therefore changes this field **without** changing `frame_hex`/`frame_b64`/`frame`, so a frame stays verifiable
  byte-for-byte and phones need no change.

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
| `400` | `POST /crowd`, `POST /organizer`, `PUT /loc/{mailbox}` | `empty_body`, `invalid_json` | body layer |
| `413` | same endpoints | `body_too_large` | body over the cap (**4096 B** generic, **2048 B** `/loc` PUT), including a chunked body with no `content-length` |
| `400` | `POST /crowd` | `invalid_zone`, `invalid_level`, `invalid_bucket`, `invalid_window_end`, `window_out_of_range`, `invalid_pubkey`, `invalid_signature`, `src_id_reserved`, `bad_signature` | uplink verification (`core/heatmap/heatmap.mjs`) |
| `400` | `POST /organizer` | `invalid_zone`, `invalid_level` | override validation |
| `400` | `PUT /loc/{mailbox}` | `body_type`, `body_keys`, `version`, `mid`, `ts`, `nonce`, `ciphertext`, `ts_out_of_range` | mailbox body validation |
| `403` | `POST /organizer` | `organizer_disabled` (`HEAT_ORGANIZER_TOKEN` unset) · `forbidden` (missing/wrong bearer) | auth |
| `404` | any | `not_found` | unknown path, unknown/expired mailbox, non-mailbox `/loc` path, unsupported method on an **unknown** path |
| `405` | any path in §4 | `method_not_allowed` (with `Allow`) | method not in that path's `Allow` list (§3): `/health`, `/heatmap` → `GET, OPTIONS`; `/crowd`, `/organizer` → `POST, OPTIONS`; `/loc/{mailbox}` → `GET, PUT, OPTIONS` |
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
| 2 | Snapshot re-emit / cache interval (`reemit_sec`) | **90 s** default (`HEAT_REEMIT_SEC` overrides; `/health` and §6.3 report the effective value) | `HEAT_CONSTANTS.reemitSec` |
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
| 25 | `/loc` mailbox map cap (RAM safety valve) | **50 000** mailboxes; on overflow the entry expiring soonest is evicted and the new `PUT` wins (a flood cannot grow the process, it can only rotate mailboxes) | `MAX_LOC_MAILBOXES` |
| 26 | `/loc` rate-limit table pruning | counters older than the 60 s window are dropped on each `/loc` request, so a rotating-IP flood cannot grow the table | `pruneLoc()` |

Restart semantics are part of the contract: after a restart, `/loc` mailboxes are gone (≤ 120 s of data, by
design), crowd aggregates restart empty (levels revert to `unknown` until 3 distinct reporters re-appear), and
organizer overrides are lost. Clients MUST tolerate `404` on `/loc` and `0x0F` on `/heatmap` without error UI.

### 9.1 Server configuration (frozen meaning; values live in the env file, never in the repo)

| Variable | Default | Meaning / constraint |
|---|---|---|
| `HEAT_HOST` | `127.0.0.1` | bind address. Keep loopback: nginx terminates TLS and proxies to it. |
| `HEAT_PORT` / `PORT` | `8787` | listen port. |
| `HEAT_SIGNING_KEY_ID` | `1` | key id from the org-key table (`1..8`) used to sign `/heatmap` frames. |
| `HEAT_SIGNING_SEED_HEX` | public RFC 8032 demo seed | Ed25519 seed; **must** be replaced from a secret store. Using the demo seed logs a warning and is never valid for production data. |
| `HEAT_ORGANIZER_TOKEN` | unset → `/organizer` disabled (`403 organizer_disabled`) | bearer token for `/organizer`; a token shorter than 16 characters logs a warning. Not exposed through the vhost. |
| `HEAT_TRUSTED_PROXIES` | `127.0.0.1,::1` | comma-separated hops allowed to speak for the client via `CF-Connecting-IP`. Empty value = trust nobody (every request looks like the proxy). `*` logs a spoofing warning and MUST NOT be used. |
| `HEAT_REEMIT_SEC` | `90` | snapshot cache/re-emit interval; changing it changes `reemit_sec` in §5 **and §6.3** plus the frame cadence (the signed frame itself is unaffected). Must be a positive integer: any other value is rejected at boot with **one** warning log line naming it, and the server runs on the 90 s default (a NaN interval would otherwise cache the snapshot forever while `/health` reported `reemit_sec: null`). |
| `HEAT_ZONES_PATH` | `fixtures/map/heat_zones.json` | zone fixture path (the installer keeps a copy outside the repo). |
| `HEAT_ORG_KEYS_PATH` | `ios/LinkUp/Resources/org_keys.json` | public-key table path; the server refuses to start when the configured `key_id` is absent, and `install.sh` rewrites it with the derived public key. |

---

## 10. Privacy invariants (non-negotiable)

1. **Zero PII on `/crowd`.** No username, `user_id`, identity key, coordinates, device model or BLE address.
   Only the §6.1 fields. `install_pubkey` is an anonymous per-install key that cannot be linked to a paired chat
   identity by the server.
2. **No IP + mailbox logging.** The server keeps no access log: its only log line is the message of an unexpected
   request error, which never contains a URL, a client IP, a mailbox id or a body. The vhost sets `access_log off`
   on `/loc/` for the same reason (the mailbox id is in the path). `/loc` state is an in-RAM map keyed by mailbox
   only.
3. **Raw IPs are never stored.** For Sybil accounting and the `/loc` rate limit the server uses the **client IP**
   and keeps only an **ephemeral, per-process salted HMAC** of its prefix (`HMAC-SHA256(ephemeral_salt, ipv4/24 |
   ipv6/48)` truncated to 8 bytes); the raw address is never persisted, logged or returned, and the salt is
   regenerated on start. The client IP is the TCP peer, **except** through a trusted proxy hop: when the peer is in
   `HEAT_TRUSTED_PROXIES` (default loopback, i.e. the local nginx) the `CF-Connecting-IP` header is honoured, and
   only if it is a real IP literal. A header from any other peer is ignored, so it cannot spoof the per-IP limit or
   the prefix cap. The rate-limit counters live in RAM per client IP for at most 60 s (item 26 in §9).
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

## 11. Client policy (frozen; §11.1 and §11.4 reconciled with the shipped client as of `main @ cd06f57`)

1. **The frozen host is compiled into both builds; the traffic is not.** Debug and Release carry
   `https://linkup.zuik.us.to` as of `main @ cd06f57`: iOS from `LINKUP_CLOUD_BASE_URL` in `ios/project.yml`
   (`settings.base`, so both configurations get the same host), expanded into the generated Info.plist key
   `LinkUpNetLocBaseURL` (`ios/project.yml` → `info.properties`); Android from `BuildConfig.UPLINK_BASE_URL`
   (`android/app/build.gradle.kts`, `defaultConfig.buildConfigField`), read only through `UplinkConfig.baseUrl`
   (`android/app/src/main/java/org/linkup/app/uplink/UplinkConfig.kt`). What is OFF by default is **consent**, and
   the gates are explicit: NET-LOC needs both RADAR-3 "share my position with friends nearby" **and** "Friend
   location over internet" (`CloudBackend.netLocEnabled(shareLocationNearby:netLocationOptIn:baseURL:)`,
   `ios/LinkUp/Services/CloudBackend.swift`; Android `UplinkOptIn.isNetLocationEnabled`, key `net_location_enabled`,
   stored `false`); crowd sync needs "Share crowd data" (`CloudBackend.crowdSyncEnabled(shareCrowdData:isConfigured:)`;
   Android `UplinkOptIn.isCrowdSharingEnabled`, key `share_crowd`, stored `false`), and that switch is user-visible in
   Settings (`ios/LinkUp/Views/SettingsView.swift`, "Crowd heatmap" section).
   **Privacy consequence:** a fresh install knows the host but sends nothing — no `POST /crowd`, no `GET /heatmap`,
   no `PUT`/`GET /loc` — until the user turns on the matching privacy switch; with every cloud switch OFF (the
   default) the app issues no NET or HEAT request at all. The client-enablement change anticipated by v1 has landed;
   what stays gated on §13 is *serving* that traffic (host install, server key, attestation).
2. **Offline-first is inviolable.** BLE discovery, pairing, radar, relay, chat and the map MUST work fully with no
   network, no NET traffic, no DNS and no retries that can block the BLE path. NET/HEAT only add.
3. **No background network.** No NET or HEAT request while the app is in the background
   (`appForeground = false` → `reason: background`). No wake-ups, no background fetch, no push.
4. **Base URL comes from build config**, never from a hard-coded literal in logic and never from user input:
   - iOS: `LINKUP_CLOUD_BASE_URL` (`ios/project.yml`) → Info.plist key `LinkUpNetLocBaseURL` → resolved once by
     `CloudBackend.baseURL(bundle:)` (`ios/LinkUp/Services/CloudBackend.swift`), which requires an absolute `https`
     URL with a host and normalises it to a directory URL. Plain `http` is accepted only for loopback in DEBUG
     builds, for the local reference server.
   - Android: `BuildConfig.UPLINK_BASE_URL` → `UplinkConfig.baseUrl`
     (`android/app/src/main/java/org/linkup/app/uplink/UplinkConfig.kt`), the single validator: it accepts only a
     bare `https://host[:port]` origin and yields `""` otherwise. `defaultConfig` gives Debug and Release the same
     value; it is overridable per machine/CI with `UPLINK_BASE_URL` in `android/gradle.properties` or
     `-PUPLINK_BASE_URL`.
   The value shipped in both builds is `https://linkup.zuik.us.to` — no trailing path, no `/api`, no port. A build
   that overrides it with anything but an HTTPS origin ends up with a disabled transport rather than plaintext.
5. **Cadence** (no faster): `/loc` PUT ≤ 1 per **15 s** per mailbox; GET ≤ 1 per **15 s** (radar open) or **60 s**
   (radar closed, sharing ON); `POST /crowd` ≥ 60 s apart; `GET /heatmap` no faster than ~90 s (the server cache
   interval) and never in a tight loop.
6. **Skip unchanged bodies.** A `/loc` GET whose `mid` equals the cached `last_net_mid` for that friend is dropped
   **before** AEAD open, so 15 s polling of a 120 s blob never trips the replay check.
7. **`FLAG_STOP` overwrites the mailbox immediately** to erase coordinates rather than waiting for the 120 s TTL.
8. **NET only when BLE is not in range** for that friend (seen ≤ 60 s ago ⇒ BLE only, no NET), which keeps server
   exposure minimal.
9. **Tolerate the contract's failure modes**: `404` on `/loc` = empty mailbox (normal), `0x0F` on `/heatmap` =
   not enough reporters (normal), `429` = back off (never retry immediately), `413` = the client sent an oversized
   body (a bug, not a retryable condition), `405` = the client called a real path with the wrong method (a bug).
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

The v1 numbers below were measured on the pre-hardening revision: at that time `server/heatmap/server.test.mjs`
could not start because `ios/LinkUp/Resources/org_keys.json` is `[]` since AUDIT-1 (`12c9070`), so `createHeatServer`
threw `signing key does not match org_keys.json key_id=1`. **That is fixed on main**: `b523467` added
`server/heatmap/fixtures/org_keys.test.json`, and `node --test server/heatmap/server.test.mjs` now reports
`# tests 20 / # pass 20 / # fail 0`. The status codes in the block below that changed in the hardening (`413`,
`405`) are corrected in §12.3. The block was produced with a scratch harness (outside this repo) that passes the
test fixture as `orgKeysPath` and drives the **real** `createHeatServer`:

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

### 12.3 Reconciliation against the hardened server (`b523467`), 2026-12-13 01:30 EET

Re-run on the exact revision that carries this document (worktree at `1b5ad73`, server code from `b523467`),
driving the real `createHeatServer` through `server/heatmap/fixtures/org_keys.test.json`:

```
$ node --test server/heatmap/server.test.mjs
# tests 20 · # pass 20 · # fail 0          (includes "the trusted proxy IP feeds the Sybil IP-prefix rules")

GET /health                → 200 {"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}
                             headers: x-content-type-options=nosniff, cache-control=no-store, acao=*
POST /health               → 405 allow=GET, OPTIONS      {"error":"method_not_allowed"}
POST /heatmap              → 405 allow=GET, OPTIONS      {"error":"method_not_allowed"}
GET  /crowd                → 405 allow=POST, OPTIONS     {"error":"method_not_allowed"}
GET  /organizer            → 405 allow=POST, OPTIONS     {"error":"method_not_allowed"}
DELETE|PATCH /loc/{mailbox}→ 405 allow=GET, PUT, OPTIONS {"error":"method_not_allowed"}
POST /crowd 4096 B         → 400 {"error":"invalid_zone"}      (body read, then validated)
POST /crowd 4097 B         → 413 {"error":"body_too_large"}    (declared content-length)
POST /crowd 4097 B chunked → 413 {"error":"body_too_large"}    (no content-length)
PUT  /loc 2048 B           → 400 {"error":"ciphertext"}        (body read, then validated)
PUT  /loc 2049 B           → 413 {"error":"body_too_large"}
3 installs, zone 7, cf-connecting-ip 198.51.100.7 / 203.0.113.9 / 192.0.2.44 (peer = loopback = trusted)
                           → 204, 204, 204; decoded frame zone 7 = 3   (distinct prefixes accepted)
same 3 installs, zone 8, trustedProxies=[] (header ignored → one prefix)
                           → decoded frame zone 8 = unknown (null)      (Sybil rule still applies)
GET /heatmap envelope      → version,snapshot_at,ttl_sec,reemit_sec,zone_count,frame_hex,frame_b64;
                             ttl=300 reemit=90 zones=32 frame=126 B     (unchanged by the hardening)
```

Unchanged by the hardening (re-verified): endpoint set, paths, mailbox DTO and its 5-key rule, `ts` ±300 s,
`/loc` TTL 120 s, `/loc` 120 req/min → `429` from request #121, `/crowd` 60 s per install → `429`, signed
`/heatmap` frame bytes, `organizer_disabled`/`forbidden`, `404` on unknown paths.

### 12.4 Files cross-checked (no wire change made)

`server/heatmap/server.mjs` (+ `README.md`, `server.test.mjs`, `fixtures/org_keys.test.json`) ·
`core/heatmap/heatmap.mjs` (constants + `verifyUplink` + frame codec) · `core/netloc/netloc.mjs` (NETLOC constants) ·
`fixtures/map/heat_zones.json` (32 zones) · `docs/spec/HEAT.md` §3/§4/§5/§6/§7 · `docs/spec/RADAR-3.md` §NET.1–§NET.5 ·
`ios/project.yml`, `ios/LinkUp/Signal/NetLoc.swift`, `android/.../NetLocClient.kt` (base-URL build config) ·
`deploy/uplink/linkup-uplink.conf`, `cloudflare-ips.conf`, `linkup-uplink.env.example`, `install.sh`, `RUNBOOK.md`
(vhost real-IP handling, edge pacing, env names).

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
3. **Server-key provisioning gap (still blocking for `/heatmap`, now scoped to Release).** Both shipped files,
   `ios/LinkUp/Resources/org_keys.json` and `android/app/src/main/assets/org_keys.json`, are `[]` as of
   `main @ cd06f57`. Debug builds do not depend on them: `OrganizerKeyStore.loadBundled()` adds the demo
   `key_id = 1` public key under `#if DEBUG` (`ios/LinkUp/Protocol/OrganizerKeyStore.swift`), and
   `android/app/src/debug/assets/org_keys.json` ships the same `key_id = 1` key (`server/heatmap/fixtures/
   org_keys.test.json` carries the identical `pk`). Re-derived for a client that now actually calls the endpoint:
   a **Debug** build can verify a `HEATMAP` frame signed by the demo key; a **Release** build has no key at all, so
   `GET /heatmap` succeeds at the HTTP level but every frame is dropped as an unknown `key_id` and the heatmap stays
   BLE/organizer-only. The reference server is affected the same way — its default `HEAT_ORG_KEYS_PATH` points at
   the empty iOS file, so it refuses to start until a key is provisioned, which is why §12.2/§12.3 drive it through
   `fixtures/org_keys.test.json`. The deployment MUST provision the server key pair from secrets and publish **only**
   the public key in both `org_keys.json` files through a reviewed change; until then `POST /crowd` works but the
   hosted `/heatmap` is unusable for Release users.
4. **Client enablement — LANDED; this item now tracks only what is still open.** The build-config host and the two
   user opt-ins described in §11.1/§11.4 exist on `main`: iOS `LINKUP_CLOUD_BASE_URL` → `LinkUpNetLocBaseURL` with
   `CloudBackend` and the visible "Crowd heatmap" switch; Android `BuildConfig.UPLINK_BASE_URL`, `UplinkConfig` and
   `UplinkOptIn`. Two names in the v1.1 text are therefore wrong now and must not be copied into new work:
   `NetLoc.netLocEnabled` is a function (`ios/LinkUp/Signal/NetLoc.swift`), not a constant, and the Android config
   type is `NetLocConfig` (constructed in `android/app/src/main/java/org/linkup/app/ble/NetLocClient.kt`), not
   `NetLocClient.Config`. Opted-in users still get nothing useful until items 1–3 land: no served host, no
   verifiable `/heatmap` key, no attestation decision.
5. **Client-IP visibility behind the proxy — RESOLVED in code (`b523467`), still an install requirement.** v1
   recorded that the server used only the socket peer address, so behind a local proxy every client collapsed to
   `127.0.0.1` and every zone published `unknown`. The server now resolves the client IP as: the TCP peer, unless
   the peer is in `HEAT_TRUSTED_PROXIES` (default `127.0.0.1,::1`, i.e. the local nginx), in which case the literal
   `CF-Connecting-IP` is used. Measured both ways (§12.3): three installs with three distinct forwarded addresses
   publish a level; the same three with the header ignored stay `unknown`. The install MUST therefore (a) keep
   `HEAT_TRUSTED_PROXIES` at the proxy hop list — never `*` — and (b) have the vhost set
   `CF-Connecting-IP: $remote_addr` from a real-IP module restricted to Cloudflare ranges
   (`deploy/uplink/cloudflare-ips.conf`). Without (b) the limits collapse again. No wire change: paths, bodies and
   status codes are exactly as frozen here.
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
- `docs/ops/DEPLOY.md` (operator summary) and `deploy/uplink/RUNBOOK.md` (deployment procedure: preflight,
  secrets, TLS, nginx, verification, day-2, rollback), with the kit `deploy/uplink/install.sh`,
  `linkup-uplink.conf`, `cloudflare-ips.conf`, `linkup-uplink.service`, `linkup-uplink.env.example`.
- Tasks: `ac613561` (this freeze), `00b75ebd` (superseded BLOCKED draft), `6ba15da4` (HEAT-1 server),
  `7bab3c55` (NET-LOC client), `19ef0112`/`#4891` (deployment inspection).

## Changelog

- **2026-12-13 — truth-sync with the shipped client (`main @ cd06f57`), no wire change.** A docs-drift audit found
  that three passages described a build that no longer exists: §0 item 4, §2 consequence 2, §11.1, §11.4, §13.3 and
  §13.4 all said NET/HEAT sync was compiled off with an empty base URL. Both apps now ship
  `https://linkup.zuik.us.to` (`ios/project.yml` → `LinkUpNetLocBaseURL`; `android/app/build.gradle.kts`
  `UPLINK_BASE_URL`) and gate every request on a user opt-in that defaults OFF, so those passages now describe the
  host as baked in and consent as the gate, and state the privacy consequence explicitly. Two names were also
  corrected: `NetLoc.netLocEnabled` is a function (`ios/LinkUp/Signal/NetLoc.swift`), and the Android config type is
  `NetLocConfig`, constructed in `android/app/src/main/java/org/linkup/app/ble/NetLocClient.kt` — not
  `NetLocClient.Config` built in `LinkUpBleService.kt`, which only receives the client instance. §13.3 was re-derived for a client that actually calls `/heatmap`: Debug builds verify frames
  through the `#if DEBUG` demo `key_id = 1`, Release builds (both `org_keys.json` are still `[]`) cannot. Endpoint
  set, DTOs, preimage, error codes, auth model and every TTL/rate/retention number are untouched; the v1 approval in
  §0 stands.
- **2026-12-13 — v1.1 (reconciled, no wire change).** Read the hardened reference server (`b523467`) back into the
  frozen text and re-measured it (§12.3): oversized bodies now answer `413 { "error": "body_too_large" }` instead
  of closing the socket (§3, §7); unsupported methods on real paths answer `405` + `Allow` instead of `404` (§3,
  §4, §7); `/health` gained the fixed `service: "linkup-uplink"` field and clients must tolerate additive fields
  (§5); the `/loc` mailbox map is capped at 50 000 entries with soonest-expiry eviction and the rate-limit table is
  pruned (§9 items 25–26); server configuration is frozen in the new §9.1 (`HEAT_TRUSTED_PROXIES`,
  `HEAT_ZONES_PATH`, `HEAT_ORG_KEYS_PATH`, …); §10.2/§10.3 now state the log policy and the trusted-proxy IP rule
  precisely; open item §13.5 (client IP behind the proxy) is resolved in code; §12.2 notes that
  `node --test server/heatmap/server.test.mjs` now passes 20/20 on main. Still no new endpoint, no DTO field, no
  preimage, no auth change: the v1 approval in §0 stands.
- **2026-12-13 — v1 (frozen).** Recovered the v0-draft (`origin/docs/uplink-api-contract`, 196 lines, `BLOCKED`)
  and upgraded it: canonical host fixed to `https://linkup.zuik.us.to` after human-lead approval (`teodor`,
  directive `ac613561`); host state re-measured (`/` = 200 static prototype, all API paths 404, `uplink.zuik.us.to`
  = `NXDOMAIN`); endpoint table, DTOs, error codes, preimage, auth, TTL/rate/retention and privacy invariants
  frozen and re-measured against running code (§12); open items restated (§13). Docs only — no wire change.
- 2026-12-12 — v0-draft. Measured `uplink.zuik.us.to` returning Cloudflare `526` (no origin vhost); verdict
  `BLOCKED`. Superseded by v1.
