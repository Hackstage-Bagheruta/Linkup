# RUNBOOK — LinkUp uplink origin on `linkup.zuik.us.to`

Task `UPLINK-DEPLOY`. Owner: teodor (human lead). Branch: `feat/uplink-deploy-package`.

`linkup.zuik.us.to` becomes the **real** LinkUp backend origin, not only the static organizer desk:

- `/` → the static organizer desk (`organizer-web/`, unchanged prototype);
- `/health`, `/crowd`, `/heatmap`, `/loc/{mailbox}` → the Node uplink service
  (`server/heatmap/server.mjs`) on `127.0.0.1:8787`, RAM only;
- `/organizer` → **never public** (bearer token, reachable only through an SSH tunnel).

## 0. Read this first — what cannot be done from this workstation

The remote install **cannot be executed from teodor's Linux workstation**. That host is on a phone
hotspot (`172.20.10.0/28`) and has **no route to the Proxmox LAN** (`192.168.100.0/24`), so it cannot
reach the Proxmox host over SSH at all. Nothing in this package was applied to a remote machine.

What *was* done here, and what remains:

| Step | Where | Status |
|---|---|---|
| Server hardening (client IP behind Cloudflare, RAM-only caps, body caps, 405/413, no IP logging) | this repo | done, `node --test server/heatmap/server.test.mjs` green |
| Deploy package (`deploy/uplink/`: systemd unit, nginx vhost, Cloudflare ranges, installer, this runbook) | this repo | done |
| Local end-to-end proof on `127.0.0.1` (all endpoints, real curl output) | this workstation | done (§7) |
| Copy the bundle to the Proxmox host | **operator**, from a machine with LAN access | TODO |
| Create `/etc/linkup-uplink/uplink.env` with the real seed + token | **operator** on the Proxmox host | TODO |
| DNS `linkup.zuik.us.to` A/AAAA + Cloudflare proxied + Full (strict) + origin cert | **operator** in Cloudflare | assumed / verify |
| `https://linkup.zuik.us.to/health` returns `200` | **operator**, verified from the public internet | TODO |

### 0.1 Measured live state (2026-12-12 23:30 UTC, from the public internet)

| probe | result today | meaning |
|---|---|---|
| `GET https://linkup.zuik.us.to/health` | **404** `text/html` — "Error response / Error code: 404 / Message: File not found." | the API is not served yet; the 404 page is Python's `http.server` template |
| `GET https://linkup.zuik.us.to/` | 200 `text/html`, 6389 B, `<title>LinkUp · Organizer desk</title>` | the desk is already live, from a **flattened** tree (`index.html`, `styles.css`, `app.js` at the site root; `/organizer-web/` answers 404) |
| `GET /fixtures/map/nibiru.geojson` | 200 `application/geo+json`, 54584 B | the desk's map fixture is live at the root-relative path |
| `GET /heatmap`, `/loc/<32 hex>`, `/organizer`, `/nope` | 404 (`http.server` page) | nothing else is served today |

So the origin currently runs **a different, older static server** (its 404 body is `python3 -m http.server`'s),
not nginx. That is why the install (§4) starts by taking ports 80/443 from it — see §4.0.

Everything from §4 on is copy-paste for the operator on the Proxmox host (root).

## 1. Topology

```
phone ──HTTPS──▶ Cloudflare edge ──HTTPS (Full strict, Origin CA cert)──▶ origin nginx
                     │                                                     │
                     │ CF-Connecting-IP (only from CF ranges, real_ip)      │ HTTP 127.0.0.1:8787
                     └────────────────────────────────────────────────────▶ linkup-uplink.service
                                                                            (node, unprivileged user,
                                                                             RAM only, no disk)
```

- nginx serves the static desk from `/opt/linkup-uplink/site` and proxies only the API paths.
- The Node server binds `127.0.0.1` only; it never talks to the internet itself.
- `CF-Connecting-IP` is honoured by Node **only** when the TCP peer is a trusted proxy hop
  (`HEAT_TRUSTED_PROXIES`, default loopback). nginx sets that header from `$remote_addr` *after*
  `real_ip` restored the Cloudflare-verified address, so a phone cannot pick its own IP bucket for
  the Sybil caps or the `/loc` rate limit.

## 2. Preconditions (Cloudflare + DNS)

1. `linkup.zuik.us.to` has an `A` record (and/or `AAAA`) for the Proxmox origin, **proxied**
   (orange cloud) in the Cloudflare zone `zuik.us.to`.
2. SSL/TLS mode for that hostname is **Full (strict)**.
3. A Cloudflare **Origin CA certificate** for `linkup.zuik.us.to` (Cloudflare dashboard → SSL/TLS →
   Origin Server → Create Certificate), installed on the origin at the placeholder paths used by the
   vhost:
   - `/etc/ssl/linkup-uplink/origin.crt` (`root:root`, `0644`)
   - `/etc/ssl/linkup-uplink/origin.key` (`root:root`, `0600`)
4. Nothing else listens on `127.0.0.1:8787` on the origin.
5. The origin can be reached on 443 (and 80 for the redirect) from Cloudflare only. Do **not** whitelist
   Cloudflare ranges solely at the firewall unless you also re-check origin IP leakage; the vhost itself
   only exposes the paths listed above.

## 3. What the installer produces

```
/opt/linkup-uplink/
├── core/heatmap/heatmap.mjs              # HEAT-0 reference (read-only at runtime)
├── fixtures/map/heat_zones.json          # 32 fixed zones
├── fixtures/map/nibiru.geojson
├── ios/LinkUp/Resources/org_keys.json    # derived public key only (key_id 1..8), never a seed
├── server/heatmap/server.mjs             # the service (HEAT + NET-LOC)
├── server/heatmap/README.md
├── site/{index.html,styles.css,app.js,domain.js,api.js,poll.js}     # desk, served at /
├── site/organizer-web/{…same files…,README.md}                      # deep-link copy of the desk
├── site/fixtures/map/nibiru.geojson
└── RUNBOOK.md                            # this file
/etc/linkup-uplink/uplink.env             # root:root 0600 – seed + organizer token (NEVER in git)
/etc/systemd/system/linkup-uplink.service
/etc/nginx/sites-available/linkup-uplink.conf   (+ symlink in sites-enabled/)
/etc/nginx/cloudflare-ips.conf            # installed only if absent
```

The systemd unit runs as the unprivileged system user `linkup-uplink`, `ProtectSystem=strict`,
`ProtectHome=yes`, `PrivateTmp=yes`, `PrivateUsers=yes`, `NoNewPrivileges=yes`, empty capability
bounding set, `SystemCallFilter=@system-service`, `MemoryDenyWriteExecute=yes`, `MemoryMax=512M`,
`TasksMax=64`, and reads its secrets from the root-only `EnvironmentFile`.

## 4. Operator sequence on the Proxmox host (copy-paste)

### 4.0 Stop the server that answers on 80/443 today

The live origin is still serving the desk from an old static server (see §0.1). nginx cannot bind a
port that is already taken, so identify and stop it first — otherwise `systemctl reload nginx` fails
with `bind() to 0.0.0.0:443 failed (99: Cannot assign requested address)` /
`(98: Address already in use)`.

```bash
# who holds :80 and :443 right now?
ss -ltnp | grep -E ':(80|443)\b'
systemctl list-units --type=service --state=running | grep -Ei 'nginx|http|caddy|python'

# typical old deployment: a bare python http.server behind Cloudflare
systemctl stop <the-old-unit> && systemctl disable <the-old-unit>
# or, if it was started by hand:
kill "$(ss -ltnpH 'sport = :80' | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -n1)"

# confirm the ports are free before installing
ss -ltnp | grep -E ':(80|443)\b' || echo "80/443 free"
```

`install.sh` also reports this for you: its prerequisites step prints `port 80 is free for nginx` or a
warning naming the process that owns the port.

### 4.1 Get the code onto the origin

From a machine that *does* have a route to the Proxmox host (teodor's hotspot does not):

```bash
# option A: rsync the repo worktree (branch feat/uplink-deploy-package)
rsync -av --exclude .git \
  ./ root@192.168.100.10:/root/linkup-src/

# option B: clone on the origin if it can reach GitHub
ssh root@192.168.100.10
git clone --branch feat/uplink-deploy-package \
  https://github.com/Hackstage-Bagheruta/Linkup.git /root/linkup-src
```

### 4.2 Secrets — root-only EnvironmentFile (do this first; the installer refuses without it)

```bash
install -d -o root -g root -m 750 /etc/linkup-uplink
install -o root -g root -m 600 /root/linkup-src/deploy/uplink/linkup-uplink.env.example \
  /etc/linkup-uplink/uplink.env
editor /etc/linkup-uplink/uplink.env
```

Fill in exactly these two values (generate them new, on the host; never reuse the repo demo key):

```bash
# Ed25519 signing seed (64 lowercase hex characters)
node -e 'console.log(require("crypto").randomBytes(32).toString("hex"))'
# organizer bearer token (32+ characters)
node -e 'console.log(require("crypto").randomBytes(32).toString("base64url"))'
```

Resulting file (values illustrative — use your own):

```ini
HEAT_HOST=127.0.0.1
HEAT_PORT=8787
HEAT_SIGNING_KEY_ID=1
HEAT_SIGNING_SEED_HEX=<64 lowercase hex characters>
HEAT_ORGANIZER_TOKEN=<32+ random characters>
HEAT_TRUSTED_PROXIES=127.0.0.1,::1
```

Check it: `stat -c '%a %U' /etc/linkup-uplink/uplink.env` → `600 root`.

### 4.3 Install (idempotent; safe to re-run for updates)

```bash
cd /root/linkup-src
./deploy/uplink/install.sh --preflight      # read-only prerequisite check, prints PASS/FAIL
./deploy/uplink/install.sh                  # installs/updates the tree, unit and vhost
```

Useful variants: `--preflight` (read-only checks), `--dry-run` (print the plan), and
`--stage-only` (build the `/opt/linkup-uplink` tree only — no systemd, no nginx, no root; handy for
staging or for testing the vhost elsewhere). Set `LINKUP_UPLINK_SITE_DIR` if the static desk must stay
in a tree that already exists on the origin, and `LINKUP_UPLINK_PREFIX` / `LINKUP_UPLINK_DOMAIN` to
move the install root or the vhost name; `install.sh` substitutes the site root into the vhost for you.

The installer refuses to continue when:

- `/etc/linkup-uplink/uplink.env` is missing, still holds `REPLACE_WITH…`, is not owned by root, or is
  readable by group/other;
- `HEAT_SIGNING_SEED_HEX` is not 64 lowercase hex characters;
- `HEAT_ORGANIZER_TOKEN` is set but shorter than 32 characters;
- `HEAT_SIGNING_KEY_ID` is outside `1..8`;
- Node.js is older than 18.

It writes the derived **public** key to `/opt/linkup-uplink/ios/LinkUp/Resources/org_keys.json` and
prints it. Keep `LINKUP_UPLINK_KEEP_ORG_KEYS=1` if you maintain that table by hand.

### 4.4 TLS certificate + nginx

```bash
install -d -o root -g root -m 700 /etc/ssl/linkup-uplink
# paste the Cloudflare Origin CA certificate/key for linkup.zuik.us.to
editor /etc/ssl/linkup-uplink/origin.crt     # 0644
editor /etc/ssl/linkup-uplink/origin.key     # 0600
chmod 644 /etc/ssl/linkup-uplink/origin.crt && chmod 600 /etc/ssl/linkup-uplink/origin.key

nginx -t                                     # must succeed before reloading
systemctl reload nginx
```

If you installed the vhost before the certificate existed, `install.sh` skipped the reload on
purpose; run `nginx -t && systemctl reload nginx` now.

Two nginx details the installer already handles, worth knowing before you edit the file:

- **HTTP/2 form.** `http2 on;` requires nginx ≥ 1.25.1. `install.sh` detects the local version and
  rewrites the vhost to `listen 443 ssl http2;` on older builds (Debian 12 ships 1.22), so `nginx -t`
  cannot fail on an unknown directive.
- **Context.** `limit_req_zone` may only appear in the `http {}` context, so the vhost must be loaded
  through the distro's `sites-enabled` include (Debian/Ubuntu default). If your nginx includes
  `sites-enabled` some other way, move those two lines into `nginx.conf`'s `http {}` block.
- **Regex braces.** The `/loc` location uses a quoted regex (`location ~ "^/loc/[0-9a-f]{32}$"`);
  nginx treats an unquoted `{` in a directive argument as the start of a block.

### 4.5 Verify on the origin, then through Cloudflare

```bash
# local service (loopback)
curl -sS http://127.0.0.1:8787/health
# {"ok":true,"service":"linkup-uplink","zone_count":32,"key_id":1,"reemit_sec":90}

systemctl status linkup-uplink --no-pager
journalctl -u linkup-uplink -n 20 --no-pager

# through nginx on the origin
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/health      # 200

# through Cloudflare, from anywhere on the public internet
curl -sS -D - -o /dev/null https://linkup.zuik.us.to/health | head -n 5
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/health       # 200
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/             # 200 (desk)
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/heatmap      # 200
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/organizer    # 404 (not public)
curl -sS -o /dev/null -w '%{http_code}\n' https://linkup.zuik.us.to/nope         # 404
```

`cf-ray:` in the response headers proves the request really went through Cloudflare.

### 4.6 Contract deltas this build brings (docs/ops/UPLINK-API.md v1.1)

The frozen contract v1.1 (`docs/ops/UPLINK-API.md`, br `docs/uplink-contract-v1`) absorbed the
hardened server. Against the older v0 draft, four things behave differently — none of them changes a
success path:

| behaviour | v1.1 (this build) |
|---|---|
| body over the cap (4 KiB `/crowd` + `/organizer`, 2 KiB `/loc`) | `413 { "error": "body_too_large" }` — a normal JSON response, **not** a dropped/closed socket |
| wrong method on a known path | `405 { "error": "method_not_allowed" }` **with an `Allow` header** (`/health`,`/heatmap` → `GET, OPTIONS`; `/crowd`,`/organizer` → `POST, OPTIONS`; `/loc/{mailbox}` → `GET, PUT, OPTIONS`) |
| `GET /health` | adds `"service": "linkup-uplink"` to the documented fields |
| client IP | `HEAT_TRUSTED_PROXIES` (default `127.0.0.1,::1`; an empty value trusts no hop and ignores `CF-Connecting-IP` entirely; `*` is accepted but logs a warning). The vhost's `proxy_set_header CF-Connecting-IP $remote_addr;` and the unit's loopback-only listener are what keep this consistent: the header a phone sends is never forwarded |

CORS preflight (`OPTIONS` → `204` with `access-control-allow-methods: GET,POST,PUT,OPTIONS`) and the
`405` + `Allow` answers are produced by the Node server, so the vhost must not short-circuit them
(no `limit_except`/`deny` on the API locations — see the comment in `linkup-uplink.conf`).

## 5. Organizer overrides (`POST /organizer`) — not public by design

The vhost answers `404` for `/organizer`; the token never crosses Cloudflare. Use an SSH tunnel:

```bash
ssh -N -L 8787:127.0.0.1:8787 root@192.168.100.10
# in another shell, on your workstation:
TOKEN="$(ssh root@192.168.100.10 'sed -n "s/^HEAT_ORGANIZER_TOKEN=//p" /etc/linkup-uplink/uplink.env')"
curl -sS -o /dev/null -w '%{http_code}\n' -X POST http://127.0.0.1:8787/organizer \
  -H "authorization: Bearer $TOKEN" -H 'content-type: application/json' \
  -d '{"zone_id":3,"level":4}'                     # 204
curl -sS http://127.0.0.1:8787/heatmap | head -c 200  # fresh organizer level wins in the frame
```

## 6. Day-2 operations

| Task | Command / note |
|---|---|
| Restart | `systemctl restart linkup-uplink` (SIGTERM is handled: the listener closes cleanly) |
| Logs | `journalctl -u linkup-uplink -f` — one startup line per secret warning, one line per unexpected request error. **No IP, mailbox id or body is ever logged.** |
| nginx logs | `/var/log/nginx/linkup-uplink.access.log` contains Cloudflare-restored client IPs; rotate/keep per the project’s privacy rules (7 days max suggested) |
| Update the code | rsync the new tree, re-run `./deploy/uplink/install.sh` (idempotent), the unit restarts |
| Rotate the organizer token | edit `/etc/linkup-uplink/uplink.env`, `systemctl restart linkup-uplink` |
| Rotate the signing key | new `HEAT_SIGNING_SEED_HEX` (optionally a new `HEAT_SIGNING_KEY_ID`), re-run `install.sh` so the derived public key lands in `org_keys.json`, then ship that public key to the app builds — **clients that do not know the key drop every HEATMAP frame** |
| Refresh Cloudflare ranges | `curl -sS https://www.cloudflare.com/ips-v4 https://www.cloudflare.com/ips-v6`, diff against `/etc/nginx/cloudflare-ips.conf`, `nginx -t && systemctl reload nginx` |
| Origin cert renewal | replace the two files in `/etc/ssl/linkup-uplink/`, `nginx -t && systemctl reload nginx` |
| State | **RAM only.** A restart empties the mailboxes (≤ 120 s TTL anyway) and the 3-minute aggregation window. That is intended; there is no database and no backup. |
| Capacity | `MemoryMax=512M`, `MemoryMax`/`TasksMax` are in the unit; the server itself caps bodies (4 KiB `/crowd`, 2 KiB `/loc`) and blind mailboxes (50 000 live) |

## 7. What was proven locally (2026-12-12, this workstation)

`node --test server/heatmap/server.test.mjs` → **20/20 pass** (health, signed uplink + rate limit,
bad signature, signed HEATMAP round-trip, `/loc` round-trip/TTL/latest-wins, malformed inputs,
405/404 routing, 413 body caps, trusted-proxy client-IP unit tests, and an end-to-end proof that the
Cloudflare client IP feeds the IP-prefix Sybil caps).

End-to-end curl matrix against the real server on `127.0.0.1:8791/8792` (15/15 checks): `/health` 200,
valid Ed25519 `POST /crowd` 204, tampered signature 400 `bad_signature`, `/organizer` without token 403
`organizer_disabled`, `/heatmap` 200 with a `frame_hex` that verifies against the org key,
`PUT /loc/<32 hex>` 204 → `GET` 200 identical body, `/nope` 404, `DELETE /health` 405 + `Allow`,
5 KiB body 413, `/organizer` with the token 204 and the level visible in the next signed frame, and the
`/loc` 120-per-minute limit keyed by the Cloudflare client IP (121st request 429, other client IP 204).

Also verified here, without root on the workstation:

- `bash -n deploy/uplink/install.sh` clean, and the installer's refusal paths exercised for real: no
  env file, example placeholders, mode 0644, organizer token < 32 chars, uppercase seed — each exits
  non-zero with the reason (`--preflight` for the read-only checks, `--dry-run` to print the plan).
- the nginx vhost parses with `crossplane` (nginx config parser) after being wrapped in `events {}` /
  `http {}` the way `sites-enabled` is included: `status ok`, 0 errors, 2 server blocks, 8 locations.
  This caught one real bug during development — an unquoted `{32}` in the `/loc` regex, which nginx
  would have read as a block start.
- **the shipped vhost was executed by a real nginx**, not only parsed: nginx 1.28.0 built from source
  in `$HOME/.cache` (no root, no docker) ran the vhost exactly as `install.sh` rewrites it, in front of
  the real Node server — `nginx -t` clean and **24/24** checks green: `/` 200 with
  `/styles.css`, `/app.js`, `/domain.js`, `/mock-service.js`, `/fixtures/map/nibiru.geojson` all 200;
  *(that run predates ORG-WEB, which replaced `mock-service.js` with `api.js` + `poll.js`; the same
  24/24 run against the new flat asset set has not been repeated yet — the whitelist and `install.sh`
  were updated with the desk, so this line is a re-run item, not a claim)*
  `/health`, `/heatmap`, `PUT`/`GET /loc/<32 hex>` proxied (200/200/204/200); `DELETE /health` → 405
  `Allow: GET, OPTIONS`; `GET /crowd` → 405; `DELETE /loc/<32 hex>` → 405; `OPTIONS` → 204 with
  `access-control-allow-methods: GET,POST,PUT,OPTIONS`; `/organizer`, `/nope`,
  `/fixtures/map/heat_zones.json`, `/deploy/uplink/linkup-uplink.env.example`, `/organizer-web/../../etc/passwd`
  all 404; `http://…:8080/health` → 301 `https://…/health`. Only the TLS listener was degraded locally
  (the local build has no SSL module), so the Cloudflare origin-certificate lines are validated on the
  origin by `nginx -t` (§4.4).
- that run found and fixed **three vhost bugs** that the static parse had missed:
  (1) `location = /` served `organizer-web/index.html` as the document of `/`, but the HTML links
  `styles.css` / `app.js` relatively, so a browser asked for `/styles.css` → 404 and the desk was dead;
  the desk is now staged flat at the site root and those five names are whitelisted;
  (2) `limit_except … deny all` on the API locations answered **403** for `OPTIONS`/`DELETE`, breaking
  the frozen contract's CORS preflight (`OPTIONS` → 204) and its `405 + Allow` rule; removed, the Node
  server answers both;
  (3) nothing stopped the old static server, so nginx could not bind 80/443 (§4.0).

To re-run the equivalent checks on the origin after installing, use §4.5 plus:

```bash
# a valid signed uplink, from the repo (demo/public key only — never the production seed)
node --input-type=module -e "
import { keyFromSeed, signUplink } from './core/heatmap/heatmap.mjs';
const k = keyFromSeed('11'.repeat(32));
console.log(JSON.stringify(signUplink({ zone_id: 12, level: 3, people_range_bucket: 3,
  window_end: Math.floor(Date.now()/1000), privateKey: k.privateKey, publicKey: k.publicKey })));
" | curl -sS -o /dev/null -w '%{http_code}\n' -X POST \
      -H 'content-type: application/json' --data-binary @- https://linkup.zuik.us.to/crowd   # 204
```

## 8. Rollback

```bash
systemctl disable --now linkup-uplink
rm -f /etc/systemd/system/linkup-uplink.service /etc/nginx/sites-enabled/linkup-uplink.conf
systemctl daemon-reload && nginx -t && systemctl reload nginx
# optional: rm -rf /opt/linkup-uplink /etc/linkup-uplink /etc/ssl/linkup-uplink
```

To fall back to *only* the static desk, keep `site/` and serve it without the API locations
(comment out the two `location ~ ^/(health|heatmap|crowd)$` / `^/loc/...` blocks) — the HTML prototype
needs no backend at all.

## 9. Known gaps / follow-ups (not part of this package)

1. **Client wiring is still off.** The mobile builds do not point at this origin yet:
   `android/…/ble/NetLocClient.kt` ships `NetLocConfig(enabled = false, baseUrl = "")`, and the iOS
   equivalent is behind the same off switch. Making builds use `https://linkup.zuik.us.to` is a client
   change (TLS-only, enabled per release) with its own task.
2. **Client trust of the new signing key.** The apps only accept HEATMAP frames from keys in their own
   `org_keys.json` / organizer-key store (AUDIT-1 ships them empty, AUDIT-2 adds confirmed import).
   Import the derived public key (`install.sh` prints it) before expecting phones to show a heatmap.
3. **Device attestation** (App Attest / Play Integrity on `POST /crowd`) is still `TBD` in
   `docs/spec/HEAT.md` §7.1/§8. Until then the Sybil layers are: per-install 60 s limit, 3 distinct
   reporters, ≤ 2 reporters per IP prefix (Cloudflare-resolved client IP), ≥ 2 distinct prefixes, MAD.
4. **No persistence by design**; a restart drops in-flight mailboxes. Acceptable for NET-LOC’s 120 s TTL.
5. **Single origin, no HA.** One Proxmox container, systemd `Restart=always`. If it dies, clients fall
   back to BLE-only (the app is offline-first) — `/heatmap` just fails to refresh.
6. The static desk at `/` is still the local prototype (fictional samples in `localStorage`); it does not
   yet call `/heatmap` or `/organizer`. That is a separate UI task.
