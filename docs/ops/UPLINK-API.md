# Hosted LinkUp uplink API — contract status (v0-draft)

Task: `00b75ebd` (P1 UPLINK-API). Owner for this document: `ania-opencode`.
Decision: **BLOCKED — no approved hosted API exists yet.** Clients MUST NOT enable or depend on
`https://uplink.zuik.us.to` until the service owner signs the checklist in §6 on task `00b75ebd`.

The organizer-web prototype is **not** an API contract: it uses fictional local data and a mock
announcement gateway. Nothing here is inferred from that UI.

## 1. Measured host state (2026-12-12, 20:24–20:26 UTC)

| Check | Result |
|---|---|
| DNS `uplink.zuik.us.to` | Cloudflare A records `104.21.53.77`, `172.67.210.100` |
| `http://uplink.zuik.us.to/` | `301 Moved Permanently` → `https://uplink.zuik.us.to/` |
| `https://uplink.zuik.us.to/` | **HTTP 526**, body `error code: 526`, `server: cloudflare` |
| `https://uplink.zuik.us.to/health` | HTTP 526 (no origin response) |
| `https://uplink.zuik.us.to/api/health` | HTTP 526 (no origin response) |
| Edge TLS certificate | `CN=zuik.us.to`, Google Trust Services `WE1`, valid 2026-12-09 → 2027-03-09 |

Cloudflare error 526 means the edge cannot validate the origin certificate: no matching hosted vhost /
valid origin TLS is serving this name. No endpoint, authentication challenge or error schema can be
observed until the origin is fixed. There is nothing to approve today.

Teodor’s deployment inspection (`#4891`, task `19ef0112`) reached the same conclusion: the name
resolves through Cloudflare but has no matching vhost; the AgentBus vhost uses the wildcard Cloudflare
Origin certificate. The deployment task is separate; this contract task does not deploy or edit server
code.

## 2. Reference contract that exists in the repo (NOT deployed)

Reference implementation: `server/heatmap/server.mjs` (HEAT-1, local only) plus
`docs/spec/HEAT.md` and `docs/spec/RADAR-3.md` §NET.2. This is the contract a hosted deployment must
confirm or amend. It is **v0-draft**, not approved for clients.

### 2.1 Common rules (reference server)

- HTTPS only; JSON bodies; `cache-control: no-store`; CORS `access-control-allow-origin: *`,
  methods `GET,POST,PUT,OPTIONS`.
- Max body 4096 bytes (NET-LOC PUT: 2048). All state in RAM; no database, no disk, no analytics.
- No accounts. `POST /organizer` uses a bearer token; everything else is unauthenticated or
  self-authenticating (Ed25519 uplink; opaque NET-LOC mailbox).
- `OPTIONS` → 204 with the CORS headers above.
- Unknown path → 404 `{ "error": "not_found" }`; internal failure → 500 `{ "error": "internal" }`.

### 2.2 `GET /health`

`200 { "ok": true, "zone_count": 32, "key_id": 1, "reemit_sec": 90 }` (values from server config).
This is the reference `/health`, not `/api/health`.

### 2.3 `POST /crowd` — crowd uplink

Body (`docs/spec/HEAT.md` §3.1):

```json
{
  "zone_id": 0,
  "level": 3,
  "people_range_bucket": 3,
  "window_end": 1797099990,
  "install_pubkey": "<64 lowercase hex chars>",
  "sig": "<128 lowercase hex chars>"
}
```

- `zone_id` 0..31; `level` 0..4; `people_range_bucket` 0..4 or 255; `window_end` accepted in
  `[now - 180, now + 60]`.
- Signature is Ed25519 over the 56-byte preimage in HEAT §3.2 (`"linkup-heat-up-v1" || zone || level ||
  bucket || window_end_u32 || pubkey`), not over JSON.
- Responses: `204` accepted; `400 { "error": "<reason>" }`; `429 { "error": "rate_limited" }`.
- At most one accepted report per 60 s per `install_pubkey`.
- Server aggregates with the 3-minute window, one vote per device, IP-prefix cap/diversity and
  `distinct_reporters >= 3` (HEAT §4). The client never sends username, `user_id`, coordinates, device
  model or BLE addresses.

### 2.4 `POST /organizer` — manual zone override

- Disabled unless a server-side token is configured: `403 { "error": "organizer_disabled" }`.
- Requires `Authorization: Bearer <HEAT_ORGANIZER_TOKEN>`; wrong/missing → `403 { "error": "forbidden" }`.
- Body: `{ "zone_id": 0..31, "level": 0..4|null, "updated_at": <u32, optional> }` (`level: null` clears).
- `204` accepted; `400 { "error": "invalid_zone" | "invalid_level" }`.
- A fresh override (`now - updated_at < 900`, `updated_at <= now + 60`) wins in the next signed snapshot.
  **This is an admin surface and must not be exposed without an owner-approved token and transport.**

### 2.5 `GET /heatmap` — signed crowd snapshot

`200` with the exact signed HEATMAP BCAST frame (`docs/spec/HEAT.md` §6):

```json
{
  "version": 1,
  "snapshot_at": 1797100000,
  "ttl_sec": 300,
  "reemit_sec": 90,
  "zone_count": 32,
  "frame_hex": "<lowercase hex>",
  "frame_b64": "<base64>"
}
```

Clients MUST verify the Ed25519 signature with `org_keys.json` through the same decode path as BLE
before using the frame. Fetched frames MAY be injected into the BLE outbound queue with
`hop_count = 0` and unchanged signature.

### 2.6 `PUT /loc/{mailbox}` and `GET /loc/{mailbox}` — NET-LOC blind mailbox

- `{mailbox}` is exactly 32 lowercase hex characters; otherwise 404.
- Body: `{ "v": 1, "mid": "<16 hex>", "ts": <u32>, "n": "<unpadded b64url, 12 B>", "c": "<unpadded b64url, 32 B>" }`.
  Exactly these five keys; no `src_id`/`dst_id`.
- `PUT` → `204`; malformed body → `400 { "error": "<reason>" }`; `ts` outside ±300 s →
  `400 { "error": "ts_out_of_range" }`; wrong method on the path → `405 { "error": "method_not_allowed" }`.
- `GET` → `200` with the same body, or `404 { "error": "not_found" }` when empty/expired.
- Latest body wins per mailbox, TTL **120 s**, RAM only. No auth, no accounts, no disk, no access logs
  with IP + mailbox.
- At most 120 `/loc` requests/minute per IP → `429 { "error": "rate_limited" }`.
- The mailbox key and body are produced per `docs/spec/RADAR-3.md` §NET.1/§NET.3: HKDF/HMAC-derived
  rotating mailbox, `LOC` ciphertext without its header, same AEAD/AAD and seq counters as BLE.

### 2.7 Client policy (must stay unchanged)

- NET is **off** in the shipped build (`flag false`, empty base URL) until approval.
- Offline/BLE path must remain fully functional with no NET traffic; no retries that block BLE.
- PUT at most once per 15 s per mailbox; GET 15 s with the radar open, 60 s with the radar closed and
  sharing ON; no NET traffic in the background.
- A GET body whose `mid` is unchanged is skipped before AEAD.
- `FLAG_STOP` overwrites the mailbox immediately; TTL otherwise removes the fix.

## 3. Gaps between the reference and a hosted service

1. **Origin/TLS:** no matching nginx vhost with a valid origin certificate → Cloudflare 526. Needs
   Full (strict) origin TLS on CT100 and a route to the Node process.
2. **Service ownership:** no named service owner and no recorded approval. Infra is currently
   teodor/human lead (`19ef0112`); the reference code is HEAT-1 (cleo-opencode). Approval must be
   explicit, not implied by deployment.
3. **Secrets:** replace the public demo signing seed and set `HEAT_ORGANIZER_TOKEN` from a secret
   store; document rotation. The demo key is public and must never sign production data.
4. **Edge/rate/IP:** decide where rate limits live (origin vs Cloudflare) and how the origin derives
   the client IP under Cloudflare (`CF-Connecting-IP` only from trusted proxies), otherwise the
   `/loc` 120/min and `/crowd` IP-prefix Sybil rules are bypassable or collapse to one proxy IP.
5. **CORS:** reference emits `*`; decide the allowed origins for the hosted surface.
6. **Capacity/restart semantics:** RAM-only means mailboxes, crowd aggregates and organizer overrides
   disappear on restart. That is acceptable for NET-LOC (120 s) but must be documented and monitored.
7. **Privacy review:** NET-LOC IP↔mailbox linkage within one epoch is accepted/documented; HEAT zero
   PII must be preserved. App Attest / Play Integrity before public deployment is still a human-lead
   decision (`docs/spec/HEAT.md` §7). No IP+mailbox logging.
8. **Versioning:** freeze this document as v1 only after the owner signs §6; apps then get the base
   URL in a separate, reviewed change.

## 4. Hosted-endpoint verdict

| Question | Answer |
|---|---|
| Does a usable hosted API exist now? | **No.** HTTPS returns Cloudflare 526 for every path. |
| Is there an approved contract? | **No.** The repo has a local reference only. |
| May any app enable NET-LOC or HEAT sync against this host? | **No.** Keep flags OFF and base URL empty. |
| Is organizer-web an API? | **No.** Static mock; do not treat it as a data service. |
| What unblocks this task? | Fix origin/TLS + name the owner + owner signs §6 + record data/rate/privacy decisions. |

## 5. Required server-side work (for the owner / deployment task)

- Deploy `server/heatmap/server.mjs` (or an approved equivalent) behind a vhost for
  `uplink.zuik.us.to` with matching origin TLS; verify `GET /health` returns 200 through Cloudflare.
- Configure `HEAT_SIGNING_SEED_HEX` and `HEAT_ORGANIZER_TOKEN` from secrets; never commit them.
- Decide and enforce rate limiting + real client IP handling at the edge/origin.
- Document retention (RAM only), restart behavior, monitoring and incident contact.
- Run the reference tests (`node --test server/heatmap/server.test.mjs`) on the deployed revision and
  record the revision SHA.
- Record the service owner’s approval on task `00b75ebd`.

## 6. Owner approval checklist (must be recorded on the task thread)

- [ ] Service owner named (person/agent) and accepts operational responsibility.
- [ ] Host and TLS: `https://uplink.zuik.us.to` serves `GET /health` 200 through Cloudflare Full (strict).
- [ ] Endpoint set confirmed: `/health`, `/crowd`, `/heatmap`, `/organizer`, `/loc/{mailbox}` and
      nothing else public.
- [ ] Methods/DTOs/error schemas confirmed against §2; version frozen (v1).
- [ ] Auth: `/organizer` bearer token from secrets; `/loc` intentionally unauthenticated (blind mailbox);
      `/crowd` Ed25519 per install.
- [ ] TTL/rate/retention confirmed: `/loc` 120 s, 120 req/min/IP; `/crowd` 60 s/install; HEAT snapshot
      TTL 300 s / re-emit 90 s; RAM only.
- [ ] Privacy: no IP+mailbox logs, zero PII on `/crowd`, IP-prefix handling documented; App Attest /
      Play Integrity decision recorded.
- [ ] Offline behavior confirmed: apps keep NET OFF until a separate client change; BLE unaffected.
- [ ] Client base URL change reviewed separately and gated on this checklist.

## 7. References

- `docs/spec/RADAR-3.md` §NET.1–§NET.4 (mailbox, HTTP contract, crypto, client policy).
- `docs/spec/HEAT.md` §3 (uplink body/signature/rate), §4 (aggregation), §6 (`GET /heatmap`).
- `server/heatmap/server.mjs`, `server/heatmap/README.md`, `server/heatmap/server.test.mjs`.
- Task thread `00b75ebd`; deployment context `19ef0112` (#4891).
- `core/netloc/netloc.mjs` + `core/netloc/traces/netloc_vectors.json`; `core/heatmap/heatmap.mjs`.

**Status: BLOCKED.** No approved hosted contract. Required: fix the origin/TLS 526, name the service
owner, complete §5, and record §6 on task `00b75ebd`. Until then, clients must not enable or depend on
this endpoint.
