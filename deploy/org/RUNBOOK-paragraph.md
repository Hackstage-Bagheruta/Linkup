# Organizer backend — deployment paragraph (deploy/org)

Adds `server/org/server.mjs` (desk API `/org/v1` + LOW-6 frame sync `/device/v1`) to the existing
`linkup.zuik.us.to` origin. It is a second loopback service (`127.0.0.1:8788`) next to the HEAT uplink
(`127.0.0.1:8787`); nginx fronts both.

```
phone ──HTTPS──▶ Cloudflare ──▶ nginx :443 ─┬─ /health /crowd /heatmap /loc/*   → 127.0.0.1:8787 (uplink)
                                            ├─ /org/v1/health, /org/v1/session → 127.0.0.1:8788 (org)
                                            ├─ /device/v1/enroll|frames|reports/active|announcements → 127.0.0.1:8788
                                            ├─ /org/v1/reports|announcements|heat|venues|pois → 404 (SSH tunnel only)
                                            └─ /                          → static organizer desk
```

## Install (operator, root, on the origin)

```bash
# 1. secrets (never in the repo)
install -d -o root -g root -m 750 /etc/linkup-org
install -o root -g root -m 600 deploy/org/org.env.example /etc/linkup-org/org.env
editor /etc/linkup-org/org.env     # ORG_SIGNING_SEED_HEX + ORG_DESK_TOKEN (32+ chars)

# 2. install (idempotent; preflight/dry-run/stage-only available)
./deploy/org/install.sh --preflight
sudo ./deploy/org/install.sh       # /opt/linkup-org + unit + /etc/nginx/linkup-org.locations.conf

# 3. verify
curl -sS http://127.0.0.1:8788/org/v1/health
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/org/v1/health    # 200
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/org/v1/reports   # 404 (by design)
```

`install.sh` writes `current/kit/nginx/linkup-org.locations.rendered.conf` and **does not** edit a live
vhost: paste the include into the `linkup.zuik.us.to` `server{}` block once, then `nginx -t` before
reloading (docs/ops/ORG-DEPLOY.md §6). The include makes the desk and its API reachable; it does not
make the heat service exist — `deploy/heat-sidecar/` is the kit that starts the second service and adds
the `/health`, `/crowd`, `/heatmap` and `/loc/…` locations this diagram shows (docs/ops/HEAT-SIDECAR.md).

## Storage

SQLite in WAL mode at `/var/lib/linkup-org/org.db` (`ORG_DB_PATH`, override or `:memory:` for a
throwaway run). Tables: `devices`, `device_tokens`, `org_users`, `org_tokens`, `reports`, `votes`,
`announcements`, `audit`. It is the only writable path in the sandbox (`StateDirectory=linkup-org`,
`ProtectSystem=strict`). Reports are LOW-6 frames: the row keeps the frame's own 1e-6 lat/lon inside
the festival bbox, the raw frame hex (so the desk and the frame feed never disagree) and **no free
text column at all**.

## Desk access

`/org/v1/session` (desk secret or username + password, scrypt) issues a 12 h bearer token; roles are `organizer` and
`lead`, and only `lead` may create users. `ORG_DESK_TOKEN` seeds a `bootstrap-lead` token at start so
the first login can be provisioned. The desk **data** endpoints are not public: use the tunnel —
`ssh -N -L 8788:127.0.0.1:8788 root@<origin>` and talk to `http://127.0.0.1:8788` with the bearer token.

## Desk credentials: the scrypt pin (D5) [RULED]

The desk password never leaves the origin, and the hash is only useful if the parameters that minted
it are the parameters that verify it. **There is no `ORG_DESK_SECRET_SCRYPT` environment variable.**
The parameters are code constants (`ORG_CONSTANTS.scrypt` in `server/org/server.mjs`) and this
section is their pin; a host that mints a hash with anything else locks every desk user out with a
`401 unauthorized` that looks like a wrong password.

```
KDF            scrypt, RFC 7914
N              16384            (cost; 2^14)
r              8                (block size)
p              1                (parallelisation)
keylen         32               (dkLen, bytes)
maxmem         default          (128*N*r = 16 MiB, under node's 32 MiB default)
salt           16 random bytes from the CSPRNG, stored as LOWERCASE HEX (32 chars) in org_users.pw_salt
password       the UTF-8 bytes of the desk secret exactly as typed (no trimming, no normalisation)
output         scrypt(password, hexdecode(salt), 32, {N,r,p}) as LOWERCASE HEX (64 chars) in org_users.pw_scrypt
compare        constant-time over SHA-256-free raw bytes; the {secret} sign-in tries every user row
               (one scrypt per row, so the loop leaks nothing about which user matched)
```

Mint a hash on a new host with the same constants (verify it against the server, do not trust it):

```bash
node -e '
const crypto = require("node:crypto");
const password = process.argv[1];
const salt = crypto.randomBytes(16).toString("hex");
const hash = crypto.scryptSync(password, Buffer.from(salt, "hex"), 32, { N: 16384, r: 8, p: 1 }).toString("hex");
console.log("pw_salt   " + salt);
console.log("pw_scrypt " + hash);
' "$DESK_PASSWORD"
```

Prefer not to write the row by hand: with the bootstrap lead token,
`POST /org/v1/users {"username","password","role"}` mints the hash **with the server's own
constants** (and enforces a 12-character minimum), so it can never drift from the pin. A manual row
is the same shape:

```sql
INSERT INTO org_users (username, role, pw_salt, pw_scrypt, created_at, disabled)
VALUES ('lead', 'lead', '<32 hex chars>', '<64 hex chars>', strftime('%s','now'), 0);
```

The password hash is only half of the desk credential: `ORG_DESK_TOKEN` (32+ chars) is the
`bootstrap-lead` bearer the operator uses once to provision the first real user, and it is a bearer,
not a password — it is never passed through scrypt and never accepted by `POST /org/v1/session`.

## Contract notes

- `POST /device/v1/frames {"frame":"<hex>"}` accepts only LOW-6 REPORT (0x03) and VOTE (0x04) frames,
  decoded by `core/reports/report.mjs` (single decoder). A phone can never submit a RESOLVE: 403.
  A rejected frame answers `400 {"error":"<LOW-6 decode reason>"}` with the validator's own word
  (`signature`, `src_id`, `out_of_bounds`, `category`, `payload_len`, `ttl`, `payload_version`,
  `unknown_kind`, …); `frame_hex_invalid` is reserved for a string that is not lowercase hex of the
  right length (ruling D3 — there is no `bad_*` spelling anywhere).
- The desk surface is the frozen nine routes and nothing else: `POST|DELETE /org/v1/session`,
  `GET /org/v1/reports`, `PATCH /org/v1/reports/{id}`, `GET|POST /org/v1/announcements`,
  `GET /org/v1/heat`, `GET /org/v1/venues`, `PATCH /org/v1/pois/{id}`. The v0 aliases `/login`,
  `/logout`, `/whoami` and `/heatmap` were removed (ruling D4) and answer `404 not_found`.
  Idempotency is by frame `msg_id`; a duplicate returns `accepted:true, duplicate:true`.
- `GET /device/v1/reports/active?since=` returns `{server_time, reports[], frames[]}` with exact
  `yes`/`no`, `status`, and lat/lon as 6-decimal **strings**.
- Thresholds/TTLs/categories are imported from `core/reports/report.mjs` — 10 categories, codes 0..9,
  thresholds 3 / 10 / 25, no duplicated magic numbers anywhere in `server/org`.
- Anti-abuse: LOW-6's 3 reports / 10 min per device (429 after), one vote per report per device,
  60 votes/hour/device, `413` body cap (4 KiB), `405` + `Allow`, `OPTIONS` 204.
- Resolution and stage updates are signed with `ORG_SIGNING_SEED_HEX` (key id 1..8) and verify through
  the same BCAST path phones use; the public half must be in the app builds' organizer key table.
