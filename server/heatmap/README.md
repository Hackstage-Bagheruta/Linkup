# HEAT-1 reference server (local, Node)

Task `6ba15da4`. This is a **local reference server**, not a production deployment:

- zero dependencies (`node:http`, `node:crypto`);
- all state in RAM (no database, no disk, no access logs with IP + mailbox);
- reuses the HEAT-0 aggregator and wire codec directly from `core/heatmap/heatmap.mjs`;
- includes the NET-LOC blind mailbox (`docs/spec/RADAR-3.md` §NET.2) from the start.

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
| `HEAT_HOST` | `127.0.0.1` | bind address (keep local) |
| `HEAT_SIGNING_KEY_ID` | `1` | key in `org_keys.json` used to sign HEATMAP |
| `HEAT_SIGNING_SEED_HEX` | public Demo Test Key #1 seed | Ed25519 seed; must match `org_keys.json` key id |
| `HEAT_REEMIT_SEC` | `90` | signed snapshot cache/re-emit interval |
| `HEAT_ORGANIZER_TOKEN` | unset (endpoint disabled) | bearer token for `POST /organizer` |

> The fallback seed is the **public demo test key** already used by the app tests. Never use it for a real
> deployment; set `HEAT_SIGNING_SEED_HEX` from an external secret instead. The repo contains only public
> keys (`ios/LinkUp/Resources/org_keys.json`, `android/app/src/main/assets/org_keys.json`).

## Endpoints

### `POST /crowd`

Body per `docs/spec/HEAT.md` §3.1. The server verifies the Ed25519 uplink signature, the 3-minute window,
the per-install 60 s rate limit, and the IP-prefix Sybil rules (via `core/heatmap`). Responses:

- `204` accepted;
- `400` `{ "error": "<reason>" }` for invalid bodies/signatures/windows;
- `429` `{ "error": "rate_limited" }` for the per-install rate limit.

Raw client IPs are never stored or logged: only an ephemeral HMAC of the IPv4 `/24` (or IPv6 `/48`) prefix
is passed to the aggregator.

### `POST /organizer`

Disabled unless `HEAT_ORGANIZER_TOKEN` is set. Requires `Authorization: Bearer <token>`.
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
- At most 120 `/loc` requests/minute per IP (`429` over the limit).
- The server cannot read the ciphertext; it is a blind mailbox. No auth, no accounts, no disk.

## Tests

```bash
node --test server/heatmap/server.test.mjs
```

The tests start the server on an ephemeral port with a controllable clock and cover: health, signed uplink
accept + rate limit, bad signature, a verifiable signed HEATMAP frame, `/loc` round-trip/latest-wins/TTL,
and malformed `/loc` bodies/paths.
