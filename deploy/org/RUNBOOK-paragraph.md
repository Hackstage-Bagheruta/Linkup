# Organizer backend — deployment paragraph (deploy/org)

Adds `server/org/server.mjs` (desk API `/org/v1` + LOW-6 frame sync `/device/v1`) to the existing
`linkup.zuik.us.to` origin. It is a second loopback service (`127.0.0.1:8788`) next to the HEAT uplink
(`127.0.0.1:8787`); nginx fronts both.

```
phone ──HTTPS──▶ Cloudflare ──▶ nginx :443 ─┬─ /health /crowd /heatmap /loc/*   → 127.0.0.1:8787 (uplink)
                                            ├─ /org/v1/health, /org/v1/session → 127.0.0.1:8788 (org)
                                            ├─ /device/v1/enroll|frames|reports/active|announcements → 127.0.0.1:8788
                                            ├─ /org/v1/reports|announcements|heatmap|users → 404 (SSH tunnel only)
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

`install.sh` inserts `include /etc/nginx/linkup-org.locations.conf;` into the uplink vhost's
`server{}` block once (keeping a timestamped backup), then runs `nginx -t` before reloading.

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

## Contract notes

- `POST /device/v1/frames {"frame":"<hex>"}` accepts only LOW-6 REPORT (0x03) and VOTE (0x04) frames,
  decoded by `core/reports/report.mjs` (single decoder). A phone can never submit a RESOLVE: 403.
  Idempotency is by frame `msg_id`; a duplicate returns `accepted:true, duplicate:true`.
- `GET /device/v1/reports/active?since=` returns `{server_time, reports[], frames[]}` with exact
  `yes`/`no`, `status`, and lat/lon as 6-decimal **strings**.
- Thresholds/TTLs/categories are imported from `core/reports/report.mjs` — 10 categories, codes 0..9,
  thresholds 3 / 10 / 25, no duplicated magic numbers anywhere in `server/org`.
- Anti-abuse: LOW-6's 3 reports / 10 min per device (429 after), one vote per report per device,
  60 votes/hour/device, `413` body cap (4 KiB), `405` + `Allow`, `OPTIONS` 204.
- Resolution and stage updates are signed with `ORG_SIGNING_SEED_HEX` (key id 1..8) and verify through
  the same BCAST path phones use; the public half must be in the app builds' organizer key table.
