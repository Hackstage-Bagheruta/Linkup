# HEAT-1 server (heatmap aggregator + NET-LOC blind mailbox, Node)

Task `6ba15da4`, hosting/ops follow-up in `deploy/uplink/` (see `deploy/uplink/RUNBOOK.md`).

- zero dependencies (`node:http`, `node:crypto`, `node:fs` — read-only at boot);
- all state in RAM (no database, no disk, no access logs with IP + mailbox);
- reuses the HEAT-0 aggregator and wire codec directly from `core/heatmap/heatmap.mjs`;
- includes the NET-LOC blind mailbox (`docs/spec/RADAR-3.md` §NET.2).

The wire contract is unchanged: the same request/response bodies and status codes as
`docs/spec/HEAT.md` §3/§6 and `docs/spec/RADAR-3.md` §NET.2. The only additions are stricter
handling of *invalid* requests (`413` for over-cap bodies, `405` + `Allow` for an unsupported
method on a known path) and the trusted-proxy client-IP resolution below.

## Run

```bash
node server/heatmap/server.mjs
# or
HEAT_PORT=8787 HEAT_HOST=127.0.0.1 node server/heatmap/server.mjs
```

Environment:

| variable | default | meaning |
|---|---|---|
| `HEAT_PORT` / `PORT` | `8787` | HTTP port |
| `HEAT_HOST` | `127.0.0.1` | bind address (keep local; nginx terminates TLS) |
| `HEAT_SIGNING_KEY_ID` | `1` | key in the org-key table used to sign HEATMAP |
| `HEAT_SIGNING_SEED_HEX` | public Demo Test Key #1 seed | Ed25519 seed; must match `key_id` in the org-key table |
| `HEAT_ORG_KEYS_PATH` | `ios/LinkUp/Resources/org_keys.json` | public-key trust table (see below) |
| `HEAT_ZONES_PATH` | `fixtures/map/heat_zones.json` | fixed zone polygons |
| `HEAT_REEMIT_SEC` | `90` | snapshot cache/re-emit interval; reported as `reemit_sec` by both `/health` and the `/heatmap` body (envelope metadata, not part of the signed frame). Anything that is not a positive integer is ignored with ONE startup warning and the 90 s default is used, so a typo cannot pin the cache |
| `HEAT_ORGANIZER_TOKEN` | unset (endpoint disabled) | bearer token for `POST /organizer` |
| `HEAT_TRUSTED_PROXIES` | `127.0.0.1,::1` | hops allowed to speak for the client via `CF-Connecting-IP`; empty = trust none |

> The fallback seed is the **public demo test key** already used by the app tests. Never use it for a real
> deployment: set `HEAT_SIGNING_SEED_HEX` from a root-only EnvironmentFile. The server refuses to start when
> `key_id` is missing from the trust table or the public key does not match the seed.

### Org-key trust table

`ios/LinkUp/Resources/org_keys.json` and `android/app/src/main/assets/org_keys.json` ship **empty** on purpose
(AUDIT-1: no organizer key in a release build). The server therefore validates its own signing key against a
table:

- tests use `server/heatmap/fixtures/org_keys.test.json` (public keys only);
- a deployment generates its table from its own seed — `deploy/uplink/install.sh` writes
  `/opt/linkup-uplink/ios/LinkUp/Resources/org_keys.json` with `{"key_id":1,"pk":"<derived public key>"}`.

## Client IP behind the TLS proxy

In production the process only ever sees nginx as its TCP peer. `CF-Connecting-IP` is honoured **only** when
the peer is in `HEAT_TRUSTED_PROXIES` (default: the loopback addresses) and the value is a real IP literal.
From any other peer the header is ignored, so a client cannot pick its own IP-prefix bucket for the Sybil caps
or dodge the per-IP rate limit. `deploy/uplink/linkup-uplink.conf` sets that header from nginx `$remote_addr`
after `real_ip` has restored the Cloudflare-verified address, so the value the server trusts is the one
Cloudflare vouched for, not one a phone typed.

Only an ephemeral HMAC of the IPv4 `/24` (or IPv6 `/48`) prefix is passed to the aggregator. Raw client IPs are
never stored and never logged; the single log line for an unexpected request error contains the error message
only (no IP, no mailbox, no body).

## Endpoints

### `GET /health`

```json
{"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}
```

### `POST /crowd`

Body per `docs/spec/HEAT.md` §3.1. The server verifies the Ed25519 uplink signature, the 3-minute window,
the per-install 60 s rate limit, and the IP-prefix Sybil rules (via `core/heatmap`). Responses:

- `204` accepted;
- `400` `{ "error": "<reason>" }` for invalid bodies/signatures/windows;
- `413` `{ "error": "body_too_large" }` above the 4 KiB cap;
- `429` `{ "error": "rate_limited" }` for the per-install rate limit.

### `POST /organizer`

Disabled unless `HEAT_ORGANIZER_TOKEN` is set (otherwise `403 organizer_disabled`); it is never exposed by the
public nginx vhost. Requires `Authorization: Bearer <token>`.
Body: `{"zone_id":0,"level":3,"updated_at":1797100000}` (`level: null` clears it; `updated_at` defaults to now).
A fresh organizer level (< 15 min) wins in the next signed snapshot (`docs/spec/HEAT.md` §4 step 1).

### `GET /heatmap`

Returns the exact signed HEATMAP BCAST frame per `docs/spec/HEAT.md` §6:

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

Clients verify `frame_hex`/`frame_b64` through the same decode path and `org_keys.json` as BLE.

### `PUT /loc/{mailbox}` and `GET /loc/{mailbox}`

NET-LOC blind mailbox, `docs/spec/RADAR-3.md` §NET.2:

```json
{"v":1,"mid":"<16 hex>","ts":<u32>,"n":"<b64url 12 B>","c":"<b64url 32 B>"}
```

- `{mailbox}` is exactly 32 lowercase hex characters.
- `PUT` keeps only the latest body for **120 s**, in RAM, and returns `204`.
- `GET` returns that body (`200`) or `404` when empty/expired.
- `ts` must be within ±300 s of server time.
- At most 120 `/loc` requests/minute per IP (`429` over the limit); both the `/loc` rate table and the
  mailbox map are pruned, and the map is capped at 50 000 live mailboxes, so a flood cannot exhaust RAM.
- The server cannot read the ciphertext; it is a blind mailbox. No auth, no accounts, no disk.

## Tests

```bash
node --test server/heatmap/server.test.mjs
```

The tests start the server on an ephemeral port with a controllable clock and cover: health, signed uplink
accept + rate limit, bad signature, a verifiable signed HEATMAP frame, `/loc` round-trip/latest-wins/TTL,
malformed `/loc` bodies/paths, `405`/`404` routing, the `413` body caps, the trusted-proxy client-IP rules
(unit + end-to-end through the Sybil IP-prefix caps), and graceful `SIGTERM` shutdown behaviour of the worker.

### End-to-end chain check (task `176ee670`)

```bash
node server/heatmap/verify_local_e2e.mjs
```

Spawns this server as a child process on a free loopback port and walks the crowd chain the way the phones
do it — 3 signed `POST /crowd` from distinct `/24`s, `GET /heatmap`, verification of the 126 B frame against
`fixtures/org_keys.test.json`, the BLE relay (`relayHeatmapFrame` at hop 1 and 2, hop 3 refused), an offline
`HeatmapClientStore` applying the relayed frame, the Release `unknown_key_id` drop (AUDIT-1), the
`reemit_sec` cache/re-sign cycle, expiry at `ttl+1`, and the `POST /organizer` override. Exit code 0 means
every step passed; CI runs it after the unit tests, and its output is the evidence in
`docs/ops/FIELD-HEATMAP-CHECKLIST.md` §1.
