# Installing the organizer backend on the host — `deploy/org/`

Contract: [`ORGANIZER-PLATFORM.md`](ORGANIZER-PLATFORM.md) **v1.2** (branch
`docs/organizer-platform-spec-e4` @ `4cdb2dc`), which supersedes v1's route surface with the lead's
**frozen route list** (§5 device: four routes, §6 desk: nine routes). Task: **`88a1711c` ORG-DEPLOY-KIT**.

`linkup.zuik.us.to` serves the static desk and 404s every API path today. That is an operator step,
not a code defect. This kit turns it into one command with checks, plus a rollback.

```bash
# on the origin host, as root, with the repository checked out
sudo deploy/org/install.sh          # or: --dry-run first, it changes nothing
sudo deploy/org/verify.sh           # the acceptance gate: exit 0 or the host is not ready
```

`install.sh` provisions the desk user itself (systemd mode) as part of that one command. A
non-systemd install — staging, the self-test — stops before the service is up, so the desk user
is provisioned once the service listens:

```bash
sudo deploy/org/install.sh --provision-desk --desk-secret-file /root/desk.txt
```

While the backend still lives on a branch (`feat/org-backend`, not on `main` yet), point the
installer at that tree — the installer refuses to run without a real service entry:

```bash
sudo deploy/org/install.sh --source /path/to/org-backend
```

| file | purpose |
|---|---|
| `deploy/org/install.sh` | the one command: release dir + `current`, state dir, `org.env` (0600), systemd unit, rendered nginx snippet |
| `deploy/org/verify.sh` | the acceptance gate: every promise is a named check, and any failure exits non-zero |
| `deploy/org/rollback.sh` | one command back to the previous release |
| `deploy/org/selftest.sh` | proves the kit itself against a temp root, no root, no systemd |
| `deploy/org/selftest/clean-host-install.sh` | the fresh-container case on its own: creates the service account in a user namespace with a clean `/etc` (§2.1) |
| `deploy/org/nginx/linkup-org.locations.conf` | the vhost snippet (shipped, never installed behind your back) |
| `deploy/org/nftables/linkup-org.nft` | the guard for a non-loopback bind: the org port answers loopback + the listed proxy sources and nothing else (§6.1) |
| `deploy/org/firewall-test.sh` | the guard's negative test: loads the rule into a throwaway netns, proves the proxy connects and an outsider is rejected |
| `deploy/org/linkup-org.service.in`, `org.env.example` | unit template and env template |
| `deploy/org/RUNBOOK-paragraph.md` | §D5, the desk-credential ruling this kit cites (§4, §7) |

Two artifacts from the earlier hand-rolled deploy commit (`48f1709`, on `feat/org-backend`) are
deliberately **not** carried into this release, because the kit above supersedes both and each is a
trap if an operator reaches for it instead: the static unit `linkup-org.service` (its `ExecStart`
pointed at `/opt/linkup-org/server/org/server.mjs` — no `current`, no `--preserve-symlinks-main`, the
shape that reproduces **D6**) and the flat snippet `linkup-uplink-org.locations.conf` (no
`access_log off`, no `/org-healthz`, so it breaks the §4 do-not-log rule that `verify.sh` gates). The
replacements are `linkup-org.service.in` and `nginx/linkup-org.locations.conf`, which `install.sh`
renders. `RUNBOOK-paragraph.md` stays: it is the RUNBOOK §D5 authority referenced below.

---

## 1. What the install produces

```
/opt/linkup-org/<release-id>/        immutable payload: server/, core/, organizer-web/, fixtures/,
                                     site/ (the desk nginx serves), kit/, docs/, RELEASE
/opt/linkup-org/current -> <id>      the only path the unit and the vhost reference
/opt/linkup-org/.releases.log        append-only switch history (rollback reads it)
/var/lib/linkup-org/                 state: org.db (SQLite WAL, contract §4). Created once.
/etc/linkup-org/org.env              0600, secrets. Generated once, never rewritten by a re-run.
/etc/systemd/system/linkup-org.service
```

Release id = the 12-char commit of the source tree, or `--release-id`. Re-running with the same id
**reuses** the release dir instead of rebuilding it, so the artifact a gate passed is the artifact
that stays. `RELEASE` records source sha, node version, key id, public key, source of the desk root,
and the state owner — the gate reads it instead of guessing.

`install.sh` prints every action (`ok` / `unchanged` / `would`), a change count, the derived signing
public key + `src_id` (for `org_keys.json`), and — once — the generated desk password.

## 2. Idempotence, and what is never touched

| thing | a second `install.sh` run |
|---|---|
| release dir (same id) | reused, byte-identical, nothing copied |
| `current` symlink | `unchanged` when it already points at this release |
| **`/var/lib/linkup-org`** | **never touched**: not created again, not chowned, not chmodded, not cleaned |
| `org.env` | kept; only the mode is enforced back to 0600. Rewritten only for `--rotate-key`, `--rotate-desk-secret`, a changed `--desk-secret-file`, or an explicit `--port` |
| signing key | kept: a re-run cannot silently re-key the phones |
| desk user | provisioning is idempotent: it logs in with the supplied password first, so a re-run reports *"already signs in"* and writes nothing; a run with no `--desk-secret-file` never calls `POST /org/v1/users` |
| unit file | rewritten only when its rendered bytes change |

## 2.1 The service account (`linkup-org`) — created, not assumed

`install.sh` runs as root, calls `install -o linkup-org -g linkup-org` and the unit runs as
`linkup-org`. Nothing used to *create* that account, so the first install on a container that had
never had it died at the first `install -d` with:

```
install: invalid user 'linkup-org'
```

and the self-test could not see it, because the self-test installs into a throwaway root as the
current user. Both halves are fixed:

* `install.sh` creates the system group and user when they are missing —
  `groupadd --system linkup-org`, `useradd --system --gid linkup-org --home-dir /var/lib/linkup-org
  --no-create-home --shell <nologin> linkup-org` — and reports **`exists (uid N) … left as it is`**
  when they already exist. It never modifies an existing account, never creates a home directory,
  and `--user`/`--group` still override the names. `--dry-run` prints the same commands with
  `would:`, `--preflight` reports whether the account is present (and changes nothing).
* `deploy/org/selftest/clean-host-install.sh` is that proof, and it runs on its own too. It
  re-executes itself under `unshare` with the subordinate id range `useradd` needs, then runs the
  **real** installer as uid 0 against a clean `/etc` (the account stripped from copies of
  `passwd`/`group`/`shadow`, `/opt`, `/var/lib` and `/var/log` on empty tmpfs — so it is a valid
  test even on CT120, where the account exists). It asserts exit 0, the user and group created,
  the state dir owned by them, a second run reporting `exists (uid N)` with the same uid, and no
  `invalid user` anywhere:

  ```bash
  deploy/org/selftest/clean-host-install.sh              # any host with user namespaces
  deploy/org/selftest/clean-host-install.sh --inside DIR # already root in a mount namespace
  ```

  `deploy/org/selftest.sh` scenario **11** runs exactly that script and counts its `RESULT` lines,
  so the self-test and the one-command check cannot drift apart. Exit 77 (`SKIP-UNSUPPORTED` +
  reason) means the host cannot run it — a `SKIP`, never a pass.

## 3. Prerequisites and preflight

`node >= 22` (**`node:sqlite`** — storage is SQLite WAL, contract §9 row 22), `curl`, `openssl`,
`useradd`/`groupadd` (shadow/passwd utils — the kit creates the service account, §2.1), systemd, and
nginx on the origin. `install.sh --preflight` checks all of it and changes nothing;
`--dry-run` prints the full plan. It refuses to install when:

* the source tree has no service entry (wrong branch — it tells you which one);
* `node` is older than 18, or has no `node:sqlite` while the entry is `server/org/server.mjs`;
* `--key-id` is outside 1..8 (contract §3: `key_id 0` is self-signed and never signs desk artifacts);
* it is not root for a real (`/`-rooted) install — `--dry-run` is the exception: it prints the
  whole plan, including the `groupadd`/`useradd` it would run, and writes nothing, so an operator
  can read it before `sudo`.

## 4. Keys and credentials

* **Organizer signing key**: 64 lowercase hex (Ed25519 seed), kept in `org.env` as
  `ORG_SIGNING_SEED_HEX`, in the environment only — never argv, never a unit `Environment=` line.
  Sources, in order: `--seed-file` › `--seed-hex` (warns: shell history) › an existing `org.env` › a
  freshly generated seed. `install.sh` derives and prints `pk` and `src_id = SHA-256(pk)[0..8]`; that
  public key must reach `org_keys.json` (SPEC §7.2) or the phones drop every desk frame.
* **Desk password**: generated (36 chars of random hex) unless `--desk-secret-file` supplies one,
  printed **once**, and **never stored in `org.env`**. It is not an environment variable: the scrypt
  hash is an `org_users` row (`N=16384 r=8 p=1 keylen=32`, 16-byte CSPRNG salt as 32 lowercase hex,
  64-hex output — RUNBOOK §D5), and `install.sh` mints it through the service's own route,
  `POST /org/v1/users`, using the `ORG_DESK_TOKEN` bootstrap bearer. The service therefore hashes
  with its own constants and the hash can never drift from the pin. Provisioning is idempotent: the
  step first tries a login, so a re-run that supplies the same password reports
  *"already signs in … (no change)"* and writes nothing. `--rotate-desk-secret` issues a new one.
* **Heat token** (optional): `ORG_HEAT_TOKEN` is carried over from an existing `org.env`, so
  `POST /organizer` on the uplink keeps working.

## 5. Every key in `org.env`

| key | contract / code authority |
|---|---|
| `ORG_HOST`, `ORG_PORT` | the bind (`--bind`, default `127.0.0.1` = loopback + nginx front door, §4; §6.1 for a split deploy). Service, vhost and gate all read the same value |
| `ORG_DB_PATH` | §4 + §9 row 22: SQLite WAL under the state dir |
| `ORG_SITE_DIR` | the desk root nginx serves for `/` (§10) |
| `ORG_SIGNING_KEY_ID`, `ORG_SIGNING_SEED_HEX` | §3, §7 (`key_id` 1..8, Ed25519 seed) |
| `ORG_DESK_USER`, `ORG_DESK_ROLE` | the desk user `install.sh` provisions, role `organizer` \| `lead` (§3) |
| `ORG_DESK_TOKEN` | the **bootstrap lead bearer** (32+ chars): the one-shot credential `install.sh --provision-desk` uses to mint the desk row. It is a bearer, never a password — `POST /org/v1/session` will not accept it |
| `ORG_HEAT_URL`, `ORG_HEAT_TOKEN` | §3 "Service → heat", §6 desk route #7 |

There is deliberately **no `ORG_DESK_SECRET_SCRYPT`**: no such variable exists in this build
(RUNBOOK §D5), and an installer that writes a key the service never reads is worse than none — the
operator believes they configured something. Secret values are **single-quoted**: systemd's
`EnvironmentFile=` does no expansion, and quoting keeps the file safe if a human sources it.
`verify.sh` reads values with `sed`, not by sourcing.

## 6. The vhost (four steps, done by you, not by the kit)

The kit writes `current/kit/nginx/linkup-org.locations.rendered.conf` (placeholders already resolved)
and never edits a live vhost. Paste it into the existing `linkup.zuik.us.to` server block — the one
that already serves the static desk — because `/org/v1` must be **same-origin** (§4):

```bash
sudo install -d /etc/nginx/linkup-org
sudo install -m 644 /opt/linkup-org/current/kit/nginx/linkup-org.locations.rendered.conf \
     /etc/nginx/linkup-org/locations.conf
# then, inside the linkup.zuik.us.to server { } block:
#     include /etc/nginx/linkup-org/locations.conf;
sudo nginx -t && sudo systemctl reload nginx
sudo deploy/org/verify.sh --nginx-check --base-url https://linkup.zuik.us.to
```

What the snippet guarantees: `access_log off` on `/org/v1`, `/device/v1` and the included block (the
§4 do-not-log rule — no line may pair an IP with a report id, install key, session or mailbox);
`Cache-Control: no-store` on API responses; a 4096 B body cap (`413` beyond it, §4); the client-supplied
`X-Forwarded-For`/`X-Real-IP` stripped, with the real address arriving only as `CF-Connecting-IP` from
the Cloudflare real-IP module (`deploy/uplink/cloudflare-ips.conf`) — needed for the desk login limit,
never logged; and `location = /org-healthz`, answered by nginx.

**Why health is nginx-side:** the frozen desk list (§6) has no `/org/v1/health`, and §6 says a client
that calls a route outside it is broken. So the deployment does not invent one upstream either; the
vhost proves *it* is alive, and `verify.sh` proves the *service* is alive through a frozen route
(`GET /org/v1/reports` → `401 unauthorized`).

## 6.1 Split containers: the bind, the guard, and the negative test

By default the service binds `127.0.0.1` and nginx on the same host proxies to it (§4). When the
proxy runs in **another container**, `127.0.0.1` is unreachable from it — that is not a
misconfiguration, it is a different deployment shape, and it used to require hand-editing `org.env`
(and then trip a `verify.sh` warning naming the deviation):

```bash
sudo deploy/org/install.sh --bind 0.0.0.0 --upstream 192.168.100.38
```

* `--bind` writes `ORG_HOST` (it is a parameter, re-checked on every run; an explicit `--bind` that
  differs is the one reason the env file is rewritten, and the `ORG_DESK_TOKEN` bootstrap bearer is
  carried over so a bind change cannot break desk provisioning).
* `--upstream` is what the rendered nginx snippet proxies to — the org host's address, **not** the
  bind address (`proxy_pass http://0.0.0.0:8788` is not a thing nginx can connect to, and
  `verify.sh` now fails it). It is recorded in `RELEASE` as `vhost_upstream=` and read back by the
  gate.
* **`--bind` is refused while the guard is not loaded.** The installer used to print "nothing is
  exposed yet: apply the shipped guard" as a note and start the unit anyway, so from the second
  `systemctl restart` returned, the desk answered every network that could route to the port
  until an operator remembered `nft -f`. That window is closed: when the bind is non-loopback
  and `inet linkup_org_guard` is not already loaded *for that port*, `install.sh` stops with
  exit 1, writes nothing, starts nothing, and prints the three ways forward — one of which is
  the flag that overrides the refusal, `--allow-unguarded-bind`. Load the guard first:

```bash
sudo nft -f deploy/org/nftables/linkup-org.nft      # check ORG_PORT + ORG_PROXIES first
sudo nft list table inet linkup_org_guard
sudo deploy/org/install.sh --bind 0.0.0.0 --upstream 192.168.100.38   # now it is allowed
```

  The check is the same one `verify.sh` gates on (one definition, `lib.sh:org_guard_covers_port`),
  it fails closed when the ruleset cannot be read, and it also refuses a table that is loaded but
  does not cover `ORG_PORT` — a guard for another port guards nothing. When you genuinely cannot
  load the guard first (a proxy container being built at the same time), `--allow-unguarded-bind`
  accepts the window *by name* and turns the refusal into a warning on stderr: the unsafe path now
  has to be typed.

* **An IPv6 `--upstream` is bracketed.** `proxy_pass` takes an authority, so `--upstream ::1`
  renders `proxy_pass http://[::1]:8788;` (RFC 3986 §3.2.2 requires the brackets — an unbracketed
  `http://::1:8788` is not a URL and nginx rejects the config). IPv4 and hostnames render
  byte-identically to before, and both directions are pinned by the self-test.

The shipped `ORG_PROXIES` is `{ 127.0.0.1, 192.168.100.21 }` — the proxy of the deployment this
kit was written for (CT100 `nginx-zuik-node`, the container behind `https://linkup.zuik.us.to`),
with the org service in CT120 at `192.168.100.38:8788`. An allowlist that names the wrong proxy
container is the one mistake that silently 502s the desk, so the defaults are the real addresses;
change them when your proxy lives somewhere else.

It is one small table (`inet linkup_org_guard`) with `policy accept`, so it does not disturb the
rest of the host firewall: on that one port it accepts loopback (v4 and v6) plus the addresses in
`ORG_PROXIES`, then `reject with tcp reset` everything else — reset, not drop, so a wrong allowlist
looks like a failed connection instead of a hang. Re-applying is a no-op (`add`/`delete`/`add`).

**The negative test** — no root, no live host, a real kernel:

```bash
deploy/org/firewall-test.sh --target 192.168.100.38:8788
```

It lints the rule (port matches, loopback allowlisted, **no** `0.0.0.0/0`, a reject after the
accepts), has `nft -c -f` accept it, then loads it into a throwaway network namespace with a
listener on `0.0.0.0:8788` and makes three probes: loopback must answer, a non-allowlisted address
must be **rejected**, and that same address must answer once it joins the allowlist. `--target`
adds the vantage-point check: the port must **not** answer from the Proxmox host (or from the
internet). That is the external half of the acceptance criterion; it is a `FAIL` when the port
answers, never a note.

`verify.sh` gates the same thing from the other side (`bind-guard`): a loopback bind passes; a
non-loopback bind passes only when the loaded `linkup_org_guard` mentions that port and carries a
reject/drop; when the gate cannot inspect nftables (not root, no `nft`) it prints one `WARN` saying
so and naming the command — instead of the old warning that flagged `ORG_HOST` by name.

## 7. Contract vs code — decision log

Every row here was a measured disagreement between `deploy/org/verify.sh` (which encodes the frozen
contract) and the service. The gate is the authority for what is *open*: **a closed row has a closing
SHA, and the gate no longer reports it.** Re-check any of them in one command (the recipe is at the
end of this section).

| id | what disagreed | status |
|---|---|---|
| **D1** | desk session body: contract §3 `{"secret"}` → `201 {token,expires_at,username,role,key_id}`; the code wanted `{user,pass}` and answered `400 invalid_credentials_body`. The aliases `/org/v1/{login,logout,whoami,heatmap}` were still served although §6 lists them as absent | **CLOSED — `58f8ba2`** (canonical body + identity in the response; the legacy `{user,pass}` shape still answers 200 for an older web bundle). Aliases **removed by `eeea60d`**; `verify.sh` now *gates* their absence (`route-removed`, all four must answer `404`) instead of warning |
| **D2** | enrollment: contract §5.0 `{install_pubkey,sig}` over `"linkup-device-enroll-v1"\|\|pubkey` (55 B) → `201 {enrolled:true}`, bearer = the pubkey hex; the code wanted a `ts` field and minted an opaque token | **CLOSED — `e3042d1`** (install-pubkey enroll token), device surface finished in `58f8ba2`. `verify.sh` gates the 55-byte preimage and the pubkey bearer |
| **D3** | §4's table spelled the decode reasons `bad_signature`/`bad_src_id`/…, while `core/reports/report.mjs` — the reference implementation §8.1 names as authoritative — returns `signature`/`src_id`/… | **CLOSED — `76b91dc`** ("one decode vocabulary end to end"); the vocabulary is a closed set, so the gate accepts the decoder's own words and no longer warns. The contract text follows in the docs lane |
| **D4** | the four superseded desk aliases still resolved, which is how a client keeps being written against them | **CLOSED — `eeea60d`** (removal), probes retargeted in `a9a8cbc`. Gated, not warned: `route-removed` **FAILS** if any of the four answers anything but `404` |
| **D6** | `server.mjs` guarded its CLI branch on `path.resolve(argv[1]) === import.meta.url`, so behind the `current` symlink it started, logged nothing and exited 0 | **CLOSED — `58f8ba2`** (realpath comparison). The unit still passes `--preserve-symlinks-main`, which is now belt-and-braces rather than load-bearing |
| **D7** | `ORG_HOST` was a constant in `lib.sh`, so any split deploy was a hand edit of `org.env` and `verify.sh` reported it by name as a §4 disagreement — while the same file shipped no rule to make the non-loopback port safe | **CLOSED — the kit changed** (task 847baae3): `--bind` / `--upstream` are parameters recorded in `RELEASE`, `deploy/org/nftables/linkup-org.nft` ships the port guard, `deploy/org/firewall-test.sh` proves it in a netns (proxy source connects, outsider rejected), and `verify.sh`'s `bind-guard` gate replaces the by-name warning |
| **D8** | `install.sh` **advised** the nftables guard and started the unit anyway: with `--bind 0.0.0.0` the desk answered anything routing to the port from the first second, unguarded, until someone ran `nft -f` — the one window this kit exists to prevent (contract §4). Same file: `--upstream ::1` was interpolated unbracketed, rendering `proxy_pass http://::1:8788`, which is not a URL | **CLOSED — this branch** (task 7e363987): a non-loopback bind is refused (exit 1, nothing written, nothing started) unless `inet linkup_org_guard` already covers `ORG_PORT`; `--allow-unguarded-bind` is the explicit, warned opt-in; the check is shared with `verify.sh` (`lib.sh:org_guard_covers_port`) and fails closed. IPv6 `--upstream` is bracketed, IPv4 is byte-identical, and the self-test pins the refusal, both ways through it, and both render directions |
| **D5** | how the desk password reaches the service. This kit wrote `ORG_DESK_SECRET_SCRYPT` and printed a password; the service never read the variable | **RULED — `ba73a3d`** (RUNBOOK §D5: *there is no `ORG_DESK_SECRET_SCRYPT`*; the hash is an `org_users` row with pinned scrypt parameters). The **kit** was wrong, so the **kit** changed: `install.sh` now provisions the row through `POST /org/v1/users` with the `ORG_DESK_TOKEN` bootstrap bearer, writes no password/hash into `org.env`, and proves the login before reporting success |

What never disagreed, and is still gated every run: SQLite WAL at `ORG_DB_PATH` under the state dir
(§4, §9 row 22), `401 unauthorized` on a bearer-less `GET /org/v1/reports`, `401` on a bearer-less
`POST /device/v1/frames`, the `org_keys.json` key model, the 4096 B body cap, and the do-not-log rule.

One item stays **informational, not a defect**: `GET /org/v1/health` answers `200`. That is a
deliberate operational route (it is what a load balancer needs) and the lead has ruled to keep it, so
the gate prints a `WARN` naming the route and never fails on it. `GET /device/v1/heatmap` correctly
answers `404`.

Re-check the whole log against any branch (temp root, no deploy, no root):

```bash
git -C <repo> archive <ref> | tar -x -C /tmp/orgbe                          # read-only export
LINKUP_ORG_ROOT=/tmp/orgroot deploy/org/install.sh --source /tmp/orgbe --no-systemd \
    --port 18799 --release-id check --seed-file /tmp/seed.txt --desk-secret-file /tmp/desk.txt
( set -a; . /tmp/orgroot/etc/linkup-org/org.env; set +a; \
  node --preserve-symlinks-main /tmp/orgroot/opt/linkup-org/current/server/org/server.mjs ) &
echo $! > /tmp/pid
deploy/org/install.sh --provision-desk --desk-secret-file /tmp/desk.txt   # the desk user
VERBOSE=1 deploy/org/verify.sh --mode process --pid-file /tmp/pid --log-file /tmp/org.log \
    --desk-secret-file /tmp/desk.txt
```

Recorded run on `feat/org-backend` @ `ba73a3d` (kit `25df11f` + the D5 provisioning change):
**20 passed, 0 failed, 1 warning, 2 skipped, exit 0**, with
`POST /org/v1/login`, `POST /org/v1/logout`, `GET /org/v1/whoami` and `GET /org/v1/heatmap` each
answering `404` under the `route-removed` gate.

## 8. The acceptance gate — what `verify.sh` checks

Gates (a failure exits 1 and names the check):

| gate | expectation |
|---|---|
| `env-file` | `org.env` mode 0600, seed 64 hex, `key_id` 1..8, `ORG_DB_PATH` inside the state dir |
| `release-layout` | `current` → a release under the prefix, `RELEASE` metadata, service entry, desk `site/index.html` |
| `state-dir` | owned by the service user, not world/group-writable |
| `service-active` | `systemctl is-active linkup-org` (or a live process in `--mode process`) |
| `liveness` | `GET /org/v1/reports` without a bearer → `401 unauthorized` |
| `session-401` | `POST /org/v1/session` with a wrong secret → `401` (§3) |
| `device-enroll` | the 55-byte preimage → `201 {enrolled:true}` (§5.0) |
| `frame-bad-signature` | an **unsigned** REPORT frame → `400` + a LOW-6 reason, never `accepted:true` |
| `frame-hex-invalid` | uppercase/non-hex frame → `400 frame_hex_invalid` |
| `device-bearer` | no bearer → `401` (§3) |
| `desk-files` / `desk-html` | the desk HTML is in the release; over HTTP when the target is the vhost |
| `no-secret-argv`, `no-secret-unit`, `no-secret-logs` | no value from `org.env` in the command line, the unit's `Environment=`, the journal or the log file; plus the do-not-log heuristic (§4) |
| `route-removed` | the four superseded desk routes (`/org/v1/{login,logout,whoami,heatmap}`) answer `404`; anything else is a failure, not a warning |
| `bind-guard` | `ORG_HOST` is loopback only (§4), **or** the non-loopback bind is covered by the loaded `linkup_org_guard` table for that port (with a reject). Cannot inspect nftables here → one `WARN` naming the command, never a pass |
| `vhost-static` | the shipped snippet keeps `access_log off`, `no-store`, the 4k cap, the upstream recorded in `RELEASE` (not `0.0.0.0`), and strips client `X-Forwarded-For` |
| `desk-roundtrip`, `desk-read`, `desk-logout`, `desk-logout-revoked` | only with `--desk-secret-file`: login `201` → read `200` → logout `204` → the token is dead |
| `nginx-config` | only with `--nginx-check`: `nginx -t` on the live config |

`WARN` lines are the §7 deltas (they do not fail the gate). `SKIP` lines always say what could not be
checked here and why — never a silent pass. No `sudo` is needed to *run* the gate beyond what the
journal and the unit file require; `--mode process --pid-file … --log-file …` runs it entirely
unprivileged.

## 8.1 Heat is not deployed with this stack — and the desk says so

`install.sh` installs the organizer backend, **not** the crowd heat service: `HEAT_GRID` stays unset
(off) and `ORG_HEAT_URL` points at `http://127.0.0.1:8787`, where nothing listens. That is deliberate
— deploying heat is the lead's call, not a side effect of installing the desk — but it used to read
as a defect, because every surface called a missing service an outage:

| surface | before | now |
|---|---|---|
| `GET /org/v1/heat` | `503 {error:"heatmap_unavailable", reason:"fetch failed"}` | `503 {error:"heat_not_deployed", deployed:false, reason:"not_deployed:ECONNREFUSED", base_url, detail}` |
| `GET /org/v1/health` | `heat.lastError:"fetch failed"` | `heat:{deployed:false, state:"not_deployed", last_error:"not_deployed:ECONNREFUSED", base_url, …}` |
| desk heat chip | "No data", panel "waiting for the first heat snapshot" | "Not deployed", and the panel says there is no heat service behind the organizer API on this host |
| desk connection chip | flipped to failing because one optional read 503'd | stays `Live`: the reports and the venue list *are* syncing |

Two findings, two words, on purpose: a **refused connection** (or DNS failure, or a 4xx from the
upstream) means heat is *not deployed*; a **timeout or a 5xx** means it is deployed and unwell and
keeps `heatmap_unavailable`. Neither ever invents a level: `zones`/`frame_hex` are absent from the
error body, and the desk renders no row instead of an estimate. When an operator does deploy heat,
nothing in the desk changes — the same panel starts showing the published levels.

**Deploying it is one command now:** `deploy/heat-sidecar/` starts the heat service on the origin from
*this* release payload (no second checkout) and supplies the `/health`, `/crowd`, `/heatmap`, `/loc/…`
nginx locations this snippet does not have — `sudo deploy/heat-sidecar/install.sh`, then paste its
include and reload. `docs/ops/HEAT-SIDECAR.md` has the runbook, the local proof (`503 heat_not_deployed`
→ `200 zones[32]`) and the rollback. `deploy/org` still installs no heat service on its own; that ruling
is unchanged.

The seam between the two halves has its own runner, `tools/e2e/org_device_roundtrip.mjs`
(device enroll → signed LOW-6 frame → device read-back → desk session → resolve → device observes).
`--local` needs no credential and boots the server from the worktree; against this host the desk leg
needs the desk password or the `ORG_DESK_TOKEN` bootstrap bearer from `/etc/linkup-org/org.env`:

```bash
node tools/e2e/org_device_roundtrip.mjs --base=https://linkup.zuik.us.to --desk-secret="$(cat /root/desk.txt)"
```

## 9. The self-test (run it before trusting the kit)

```bash
deploy/org/selftest.sh            # 116 checks, ~40 s, no root, no systemd, no nginx, no host
deploy/org/selftest.sh --keep     # keep the temp install root for inspection
```

It installs into `$HOME/.cache/tmp` on a high port as the current user and proves, in order: `--dry-run`
writes nothing — and, run as that unprivileged user against the **real** `/`, still exits 0 while
creating nothing (`--dry-run` is how an operator checks the plan before `sudo`, so it must not need
root); a real install lays out release + `current` + 0600 env + unit + snippet; a re-run
changes nothing and the state dir survives (marker file and signing key unchanged); `install.sh
--provision-desk` mints the desk row through the service and proves the login, a second run reports
*"already signs in … (no change)"*, and `org.env` is asserted to carry **no** password or hash;
`verify.sh` is **green** (including the login roundtrip); then three **deliberate failures** — signing seed removed →
`FAIL env-file`; `org.env` at 0644 → `FAIL env-file` (mode); service stopped → `FAIL service-active` —
each with `verify.sh` exiting 1 for the *right* reason; then a second release, a `rollback.sh --dry-run`
that changes nothing, a real rollback that keeps the state dir, `--list` honesty, and a refusal for an
unknown release. Then the three checks that close the gaps found on the first real deploy:

* **11 — the service account on a clean host.** `deploy/org/selftest/clean-host-install.sh`: the
  real installer, as uid 0, against a `/etc` with no `linkup-org` user and no group (a user
  namespace with its own mount namespace stands in for a fresh container). It must exit 0 — the old
  defect was `install: invalid user 'linkup-org'` — create the user and group, own the state dir,
  and leave the account alone on a second run. No user namespaces here → `SKIP` with the reason,
  never a pass (§2.1).
* **12 — the firewall guard.** `deploy/org/firewall-test.sh` lints and syntax-checks
  `nftables/linkup-org.nft`, then loads it into a throwaway netns where loopback must reach the port,
  a non-allowlisted address must be **rejected**, and an allowlisted one must get through (§6.1).
* **13 — the bind is a parameter.** `install.sh --bind 0.0.0.0 --upstream 192.168.100.38
  --allow-unguarded-bind` must record `ORG_HOST=0.0.0.0` and `vhost_upstream=` in `RELEASE`, render
  the snippet for the org host, keep `verify.sh` green on the vhost, report the bind as
  `WARN bind-guard` (gated, not flagged by name), warn about the accepted window, and refuse a
  `--bind` that is not an address. Without the flag the same command must exit 1 and name
  `--allow-unguarded-bind`; with the guard loaded (a stub `nft` stands in for root) it must go
  through; with a guard loaded for another port it must still refuse. `--upstream ::1` must render
  `proxy_pass http://[::1]:PORT;` and never `http://::1:PORT`, while the IPv4 render stays
  byte-identical — four checks, both directions.

The service under test is `deploy/org/selftest/contract-fixture-server.mjs` — a **test double** for the
responses the gate asserts, clearly labelled as such. The product backend is `server/org/`.

To reproduce the §7 delta table against the real backend (this is what produced it):

```bash
git -C <repo> archive feat/org-backend | tar -x -C /tmp/orgbe                    # read-only export
LINKUP_ORG_ROOT=/tmp/orgroot deploy/org/install.sh --source /tmp/orgbe --no-systemd \
    --port 18799 --release-id real-backend --seed-file /tmp/seed.txt --desk-secret-file /tmp/desk.txt
( set -a; . /tmp/orgroot/etc/linkup-org/org.env; set +a; \
  node --preserve-symlinks-main /tmp/orgroot/opt/linkup-org/current/server/org/server.mjs ) &
deploy/org/verify.sh --mode process --pid-file /tmp/pid --log-file /tmp/org.log \
    --desk-secret-file /tmp/desk.txt                                 # exit 1, D1/D2 named
```

## 10. Rollback

```bash
sudo deploy/org/rollback.sh --list              # releases on disk, which one is current, switch history
sudo deploy/org/rollback.sh --dry-run           # the plan, changes nothing
sudo deploy/org/rollback.sh                     # current -> the release it replaced
sudo deploy/org/rollback.sh --to <id>           # or a specific release
sudo deploy/org/rollback.sh --verify            # flip, restart, then run the gate
```

What survives, unchanged: **`/var/lib/linkup-org`** (org.db + WAL — a schema downgrade is a human
decision, not something a script should guess), `org.env` (the signing key is *not* rotated, so no
phone has to be re-keyed), and the release you rolled away from (rolling forward is the same command
with `--to`). What changes: one symlink, and a service restart.

## 11. One-minute checklist

Ports: `443` nginx · `8788` organizer service (`ORG_PORT`; loopback only, or — for a split deploy —
non-loopback **and** covered by `nft linkup_org_guard`, §6.1) · `8787` uplink heatmap (loopback,
unchanged). Nothing else listens.

Permissions: `/etc/linkup-org/org.env` `root:root 0600` · `/var/lib/linkup-org` `linkup-org:linkup-org
0750` · `/opt/linkup-org` owned by root, read-only to the service · unit runs as `linkup-org` with
`NoNewPrivileges`, `ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `PrivateDevices`,
`RestrictAddressFamilies=AF_INET AF_INET6`, `ReadWritePaths=/var/lib/linkup-org`, `UMask=0077` — and
deliberately **no** `MemoryDenyWriteExecute` (V8 needs W+X for its JIT; the service would not boot).

Day-2: `systemctl status linkup-org` · `journalctl -u linkup-org -n 50 --no-pager` · back up one
directory (`tar czf /root/org-$(date +%F).tgz -C /var/lib linkup-org` — it holds the desk users) ·
rotate the desk password with `install.sh --rotate-desk-secret`, the signing key with `--rotate-key`
(then re-key the phones). The desk password lives in `org.db`, the bootstrap bearer in `org.env`;
neither is the other, and neither belongs in the repository.

## 12. Privacy invariants this deployment must not break

* No access log line may pair a client IP with a report id, an install key, a session or a mailbox
  (§4, UPLINK-API §10) — hence `access_log off` and the gate's log scan.
* The service never writes a client IP to its own log; the address reaches it only as
  `CF-Connecting-IP` for rate limiting.
* Reports carry no free text, no photo, no name (§8.2/§8.4); the deployment adds no column and no store.
* `/org/v1` stays same-origin: the desk is served from the same vhost, so there is no wildcard CORS to
  widen (§4).
