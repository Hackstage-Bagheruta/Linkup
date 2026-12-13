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
| `HEAT_GRID` | unset (routes absent) | HEAT-GRID v2: only the exact value `1` mounts `POST /grid` and `GET /grid` (docs/spec/HEAT-GRID.md §4) |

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

### `POST /grid` and `GET /grid` — HEAT-GRID v2, off by default

`docs/spec/HEAT-GRID.md` replaces the 32 fixed Nibiru zones with a venue-agnostic ~50 m grid, so the heatmap
works at every location instead of only at Nibiru. The server side is **additive and dark by default**: with
`HEAT_GRID` unset, `/grid` is an unknown path (`404 not_found`, exactly like any other), `/health` carries no
grid fields, and every v1 byte on every v1 route is unchanged — a rollback is one environment variable.

`POST /grid` (body per §4.1) is a v2 uplink: `cell_id` instead of `zone_id`, signed over the 63-byte v2 preimage
(`"linkup-heat-up-v2"` domain, so a v1 signature can never be replayed as a v2 one).

```json
{"cell_id":239070057917,"level":3,"people_bucket":3,"window_end":1797128265,"install_pubkey":"<64 hex>","sig":"<128 hex>"}
```

- `204` accepted;
- `400` `{ "error": "<reason>" }` — `invalid_cell_id`, `cell_id_range` (`cell_id >= 2^40`, §9 ruling 2),
  `invalid_level`, `invalid_bucket`, `invalid_window_end`, `window_out_of_range`, `invalid_pubkey`,
  `invalid_signature`, `src_id_reserved`;
- `401` `{ "error": "bad_signature" }` — the one status reserved for a signature that does not verify;
- `429` `{ "error": "rate_limited" }` — the same per-install 60 s rule as `/crowd`, on a separate table, so a v2
  report cannot spend a v1 client's budget;
- `413` above the 4 KiB cap, like every other JSON route.

`GET /grid?cell=<id>` returns the signed region frame for the region that cell belongs to (§4.2):

```json
{"version":2,"snapshot_at":1797128291,"ttl_sec":300,"reemit_sec":2,"cell_count":1,
 "frame_hex":"<lowercase hex>","frame_b64":"<base64>"}
```

- **Region**: a 4×4 block of cells — exactly `maxCellsPerPayload` (16), so one frame can hold every publishable
  cell of its region with nothing clipped. It is two integer divisions on the unpacked cell index, so every port
  derives the same region from a cell id alone and the choice never appears on the wire.
- **Frame**: a v2 payload in the ordinary v1 BCAST envelope (38-byte header + payload + 64-byte Ed25519
  signature), 116 B at hop 0 with one cell and at most 206 B in a full region — always inside the 512 B BLE cap.
  Phones verify and relay it exactly like a v1 HEATMAP frame; the two payload versions are mutually unreadable
  (`bad_payload_ver` / `wrong_version`) rather than mutually corrupting.
- `404` `{ "error": "no_grid_data" }` when the region has nothing publishable. There is no empty v2 frame: the
  encoder refuses zero cells and a placeholder cell would put a made-up level on the wire. `insufficient`
  (fewer than 3 distinct installs) and `no_data` are states the client says, not levels the server ships (§5.3).
- Without `?cell` the server answers for the region of the lowest publishable cell id — deterministic, derived
  from data only.
- The response is cached and re-signed on the same `reemit_sec` cycle as `/heatmap`, and `reemit_sec` in the body
  is the **effective** value the server evicts on, the same one `/health` reports (HEAT-REEMIT-FIELD).
- `405` + `Allow: GET, POST, OPTIONS` for any other method. `POST /organizer` accepts `cell_id` instead of
  `zone_id` on the same token to override one cell (§5.4); a body without `cell_id`, or any body with the flag
  off, takes the v1 zone path unchanged.

With the flag on, `/health` adds `grid: true`, `grid_cell_count` and `grid_region_count`; with it off, the body
is the v1 one above.

---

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

HEAT-GRID v2 (suite named `HEAT-GRID v2: /grid exists only with HEAT_GRID=1 and publishes from 3 distinct
installs`) adds: the flag matrix (`1` vs unset vs `0`/`true`/typo), `/grid` absent as `404 not_found` with the
flag off, the 63-byte v2 preimage and its refusals (`invalid_cell_id`, `cell_id_range`, `invalid_bucket`,
`window_out_of_range`, `bad_signature` → `401`), the separate v2 rate table, region derivation, the empty region
`404 no_grid_data`, the v2 frame decoding back to the reported level with `frame_b64 == base64(frame_hex)`, the
`cell_id` organizer override, and the invariant that the v2 routes do not move the v1 byte stream.

### End-to-end chain check (task `176ee670`)

```bash
node server/heatmap/verify_local_e2e.mjs
```

Spawns this server as a child process on a free loopback port and walks the crowd chain the way the phones
do it — 3 signed `POST /crowd` from distinct `/24`s, `GET /heatmap`, verification of the 126 B frame against
`fixtures/org_keys.test.json`, the BLE relay (`relayHeatmapFrame` at hop 1 and 2, hop 3 refused), an offline
`HeatmapClientStore` applying the relayed frame, the Release `unknown_key_id` drop (AUDIT-1), the
`reemit_sec` cache/re-sign cycle, expiry at `ttl+1`, and the `POST /organizer` override. Steps 13 and 14 are the
HEAT-GRID v2 half: `/grid` answering `404 not_found` with `HEAT_GRID` unset and no grid fields in `/health`, then
a second server with `HEAT_GRID=1` taking three signed v2 uplinks from distinct `/24`s, a `429` for a repeat
install, and `GET /grid?cell=` returning a 116 B region frame that verifies against `fixtures/org_keys.test.json`
and carries the reported level. Exit code 0 means every step passed; CI runs it after the unit tests, and its
output is the evidence in `docs/ops/FIELD-HEATMAP-CHECKLIST.md` §1.
