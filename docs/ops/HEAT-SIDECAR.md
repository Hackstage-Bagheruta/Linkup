# HEAT-SIDECAR — the crowd-heat service that is missing next to the organizer desk

Task `2c6d08ce` (UPLINK-DEPLOY, the heat half). Kit: `deploy/heat-sidecar/`. Owner of the deploy:
teodor (human lead). **Nothing in this file was applied to the live host**: the workstation that
wrote it cannot reach it (see `deploy/uplink/RUNBOOK.md` §0) and this task is the code, not the deploy.

`deploy/org` installs the organizer backend: the desk, `/org/v1`, `/device/v1`, on
`127.0.0.1:8788`. `GET /org/v1/heat` is a **proxy** — it re-reads the heat service's own
`GET /heatmap` and never computes a level itself (`server/org/heat.mjs`). Nothing on that host runs
the heat service, so the proxy honestly answers `503 heat_not_deployed`.

`deploy/uplink` is **not** that missing half: it is the *standalone* uplink origin — it stages its
own copy of the desk into `/opt/linkup-uplink/site` and installs its own nginx vhost for
`linkup.zuik.us.to`. Run on the organizer host it would fight the desk deployment for `/` and 443.

Two things were therefore missing, and this kit is both:

1. **a sidecar install path** — the heat service from the *organizer release payload* (no second
   checkout, no second copy of the code), a systemd unit, a secrets file and a trust table;
2. **the phone-facing nginx locations** — the desk deployment's snippet proxies `/org/v1` and
   `/device/v1` only, so `/health`, `/crowd`, `/heatmap` and `/loc/…` answer 404 at the edge even
   when the service is running.

## 1. Measured live state (2026-12-13 05:05 UTC, from the public internet)

| probe | answer | meaning |
|---|---|---|
| `GET https://linkup.zuik.us.to/` | `200 text/html`, `<title>LinkUp - organizer desk</title>` | the desk is live |
| `GET https://linkup.zuik.us.to/org-healthz` | `200 {"ok":true,"vhost":"linkup-org","desk":"static"}` | the organizer vhost is in place |
| `GET https://linkup.zuik.us.to/org/v1/health` | `200 … "heat":{"baseUrl":"http://127.0.0.1:8787","lastError":"fetch failed"}` | the desk API is live, its heat upstream is not |
| `GET https://linkup.zuik.us.to/org/v1/heat` | `401 {"error":"unauthorized"}` (bearer required) → with a bearer: `503 heat_not_deployed` | the proxy has nothing to read |
| `GET https://linkup.zuik.us.to/health` | `404 text/plain` | no uplink location in the vhost |
| `GET https://linkup.zuik.us.to/heatmap`, `/crowd`, `/loc/<32 hex>` | `404` | same: the routes do not exist at the edge |

So the deploy gap is exactly two lines of infrastructure: **start the process** and **route the
paths**. The code for both already exists in this repo and is exercised by the suites in §3.

## 2. Topology this kit produces

```
phone ──HTTPS──▶ Cloudflare ──▶ nginx :443 (existing linkup.zuik.us.to server block)
                                  ├─ /org/v1/…, /device/v1/…  -> 127.0.0.1:8788  linkup-org   (unchanged)
                                  ├─ /health /crowd /heatmap /loc/… /grid
                                  │                            -> 127.0.0.1:8787  linkup-heat  (THIS KIT)
                                  └─ /                          -> the static desk (unchanged)
desk API ──GET /heatmap──▶ 127.0.0.1:8787   (ORG_HEAT_URL, already the default)
/organizer ── SSH tunnel only ──▶ 127.0.0.1:8787   (404 at the edge, on purpose)
```

What `install.sh` writes on the origin (and nothing else):

```
${ORG_PREFIX}/current/…                the ORGANIZER release payload — the sidecar runs FROM it.
                                       server/heatmap/server.mjs + core/heatmap/ + fixtures/map/heat_zones.json
                                       are already in the payload `deploy/org/install.sh` stages, so an
                                       org upgrade (`deploy/org/rollback.sh`) moves the sidecar with it.
/etc/linkup-heat/heat.env              0600 root:root — HEAT_SIGNING_SEED_HEX, HEAT_ORGANIZER_TOKEN, paths
/etc/linkup-heat/org_keys.json         0644 — the PUBLIC half only: the uplink's own trust table
/etc/systemd/system/linkup-heat.service   rendered from deploy/heat-sidecar/linkup-heat.service.in
/etc/nginx/linkup-heat/locations.conf  rendered snippet; **a human pastes the include** (§4)
```

The unit is the same hardening posture as `deploy/uplink/linkup-uplink.service` (dedicated system
user, `ProtectSystem=strict`, `ProtectHome=yes`, `PrivateUsers=yes`, empty capability set,
`SystemCallFilter=@system-service`, `MemoryMax=512M`, `ReadWritePaths=` — the service is RAM-only).

**Signing key default.** If `/etc/linkup-org/org.env` carries `ORG_SIGNING_SEED_HEX`, the sidecar
reuses it, so `GET /org/v1/heat` answers `upstream_frame_verified: true` (the desk decodes the frame
with the key_id it already trusts) and the phones need **no second provisioning step**. With a
separate heat seed the desk structurally parses the frame and re-signs the levels with the organizer
key (`upstream_frame_verified: false`, `resigned: true`, same levels) — correct, but a second key to
ship. `--rotate-seed` mints a fresh one.

## 3. Proof that needs no deploy (run 2026-12-13, node 22.23.4, linux/x64)

### 3.1 The whole flip, on loopback: `503 heat_not_deployed` → `200 zones[32]`

```bash
node deploy/heat-sidecar/selftest.mjs      # exit 0 = 11/11
```

```text
PASS  1 desk with no sidecar: GET /org/v1/heat                     503 heat_not_deployed deployed=false reason=not_deployed:ECONNREFUSED
PASS  2 and it says why, in the words the desk shows               base_url=http://127.0.0.1:42125 reason=not_deployed:ECONNREFUSED
PASS  3 and it invents no levels                                   zones key absent
PASS  4 sidecar starts through the release `current` symlink       pid 1145127 /health {"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}
PASS  5 the zone table came from the organizer release             zone_count=32 key_id=1
PASS  6 GET /heatmap is the signed HEATMAP frame the phones read   frame=126 B headers verify key_id=1 snapshot_at=1797138595
PASS  7 desk with the sidecar: GET /org/v1/heat                    200 zones=32 upstream_frame_verified=true
PASS  8 the desk VERIFIES the frame instead of re-signing it       shares the organizer key (key_id 1) -> resigned=false
PASS  9 every zone carries a level, not an estimate                zone0={"zone_id":0,"level":"unknown"}
PASS 10 POST /org/v1/heat/0 steers the next snapshot               level -> 4
PASS 11 sidecar stopped: a fresh desk says heat is not deployed    503 heat_not_deployed reason=not_deployed:ECONNREFUSED

11/11 steps passed on node v22.23.4 (linux/x64)
```

It builds the organizer release layout (`<prefix>/<release>/…` + the `current` symlink), starts the
service **through that symlink** — the exact `ExecStart=` of the shipped unit — and drives the desk
through `createOrgServer()`, the factory `server/org/server.mjs` runs. Nothing is written outside a
temp dir, no root, no systemd, no nginx.

### 3.2 The installer's own behaviour

```bash
node --test deploy/heat-sidecar/install.test.mjs        # 9/9
```

| check | why it matters |
|---|---|
| refuses a host without the organizer release / without the heat service | an installer that half-works is worse than none |
| `--stage-only` writes `heat.env` **0600**, a rendered unit, the snippet, a public-only table | the mode used by the operator's dry run and by this test |
| the unit's `ExecStart` goes through `…/current/server/heatmap/server.mjs` | the release layout, and the D6 bug below |
| no seed and no token in the unit; the table has `pk` only | a unit file is world-readable |
| a second run keeps the seed and does not rewrite `heat.env` | re-running must not re-key every phone |
| `--dry-run` creates nothing | an operator checks the plan before `sudo` |
| a `heat.env` at 0644 is refused | secrets file mode |
| `--print-nginx` renders the snippet, touches nothing | the include is a human step |

### 3.3 The bug that would have made the sidecar look healthy while serving nothing

`server/heatmap/server.mjs` decided "am I the main module?" with
`path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)`. Started through a symlink — which
is exactly what a release layout does (`/opt/linkup-org/current/…`) — that comparison is false: the
process starts, opens no port, prints nothing and exits 0, and `Restart=always` reports a healthy
unit that answers 404. `server/org/server.mjs` already fixed this (D6); the heat entry point had not.
Fixed here (realpath on both sides) with a regression test that starts the CLI through a symlink:

```text
ok 4 - the CLI starts through a symlinked entry point (the release `current` layout)
```

Without the fix that test fails (`not ok 4`, 40/41), which is how it was found.

### 3.4 The suites that already covered the service

```bash
node --test server/heatmap/server.test.mjs      # 41/41 (40 before the symlink test)
node --test core/heatmap/heatmap.test.mjs       # 10/10
node server/heatmap/verify_local_e2e.mjs        # 14/14 (uploads, signed frame, BLE relay, expiry, override)
```

## 4. The one thing a human still has to run

On the origin, as root, from a checkout of this repo:

```bash
sudo deploy/heat-sidecar/install.sh
```

then, once, inside the existing `linkup.zuik.us.to` `server { }` block:

```
include /etc/nginx/linkup-heat/locations.conf;
```

and reload:

```bash
sudo nginx -t && sudo systemctl reload nginx     # <-- THE ONE LINE
```

`install.sh` prints the include line and this command at the end, and only reloads by itself when the
include is already present (it never edits a live vhost — same rule as `deploy/org`). It is
idempotent, keeps an existing `heat.env`, and `--preflight` / `--dry-run` change nothing.

Then prove it from the public internet:

```bash
curl -sS https://linkup.zuik.us.to/health
# {"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}

curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/heatmap        # 200
curl -sS -H "Authorization: Bearer $ORG_DESK_TOKEN" \
     https://linkup.zuik.us.to/org/v1/heat | head -c 200                           # 200 {"zones":[…
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/organizer      # 404 (tunnel only)
```

`ORG_DESK_TOKEN` is the bootstrap lead bearer in `/etc/linkup-org/org.env`; `ORG_HEAT_URL` there
already points at `http://127.0.0.1:8787`, so the desk needs **no** change. If the operator ever
moves the sidecar to another port, `install.sh` warns when the two disagree.

### 4.1 Provisioning the public key into the phones (only with a separate heat seed)

The installer prints `key_id`, `pk` and `src_id` for the seed it used, and writes the public half to
`/etc/linkup-heat/org_keys.json`. A **Release** build ships `ios/LinkUp/Resources/org_keys.json` and
`android/…/org_keys.json` empty (AUDIT-1), so it drops a HEATMAP frame from a key it does not carry
(`unknown_key_id`) until that `pk` reaches the build's organizer key table (SPEC §7.2/§8). With the
default (the organizer seed) the desk's own anchor already covers it.

## 5. What is still NOT verified here — and cannot be

| item | state | owner / how |
|---|---|---|
| the process running on the origin | **NOT DONE** | operator: `sudo deploy/heat-sidecar/install.sh` on the host |
| the nginx include + reload | **NOT DONE** | operator: the one-line command in §4 |
| TLS/Cloudflare path for `/health`, `/heatmap`, `/loc` | **NOT VERIFIED** | needs the live host; the Curl lines in §4 are the check |
| a real phone uploading (`POST /crowd` over the internet) | **PENDING** | `docs/ops/FIELD-HEATMAP-CHECKLIST.md` (54de9dae) |
| the BLE relay and the map render | **PENDING** | two phones, an owner with devices |

Nothing above was run against `linkup.zuik.us.to`: this workstation cannot reach the origin
(`deploy/uplink/RUNBOOK.md` §0).

## 6. Rollback

```bash
sudo systemctl disable --now linkup-heat
sudo rm -f /etc/systemd/system/linkup-heat.service /etc/nginx/linkup-heat/locations.conf
sudo nginx -t && sudo systemctl reload nginx
# optional: sudo rm -rf /etc/linkup-heat
```

Removing the include and the unit puts the host back exactly where it is today: `/health`,
`/crowd`, `/heatmap` 404, `GET /org/v1/heat` `503 heat_not_deployed`, and the desk still says so
instead of painting an outage.

## 7. Related

- `deploy/org/RUNBOOK-paragraph.md` — the organizer backend (this kit is the second service in its
  topology diagram, and the paragraph now points here instead of claiming the installer edits a vhost).
- `docs/ops/ORG-DEPLOY.md` §8.1 — why the desk distinguishes `heat_not_deployed` from
  `heatmap_unavailable`; §5 — `ORG_HEAT_URL` / `ORG_HEAT_TOKEN`.
- `deploy/uplink/RUNBOOK.md` — the *standalone* uplink origin (different deployment).
- `server/heatmap/README.md` — the service's own env table and endpoints.
- `docs/ops/UPLINK-API.md` — the frozen wire contract the vhost must not contradict.
