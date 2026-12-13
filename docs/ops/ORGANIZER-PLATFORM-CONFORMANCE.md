# Organizer platform — conformance harness

Tasks: **`4bbac11d` ORG-REPORTS-SYNC** (desk half) and **`1d93e33b` CONFORMANCE-DEVICE** (device
half). One deliverable, one file: `server/org/conformance.test.mjs`, wired into CI next to the other
`node --test` lines. The desk surface (`/org/v1`) is §3, the device surface (`/device/v1`) is §8.

This harness is **verification code written by the verifier, not by the implementer**. It never
imports implementation internals to agree with them: every expected byte comes from
`core/reports/report.mjs` (the LOW-6 reference implementation), `core/heatmap/heatmap.mjs`, the frozen
spec, or the contract text.

---

## 1. What it is, and how to run it

```bash
node --test server/org/conformance.test.mjs          # CI entry point
ORG_QA_VERBOSE=1 node --test server/org/conformance.test.mjs   # dump payloads on failure
```

| Behaviour | Detail |
|---|---|
| Service absent | The suite **skips with a reason** (`server/org/ service not in this tree yet — expected server/org/server.mjs from ORG-BACKEND (d2fa3447)`). It never passes silently. |
| Service present but broken | **Hard failure**, never a skip (e.g. no usable factory, no listen port, no desk credentials). |
| Boot | Random port (`port: 0`), **temp SQLite** under `$TMPDIR/orgqa-XXXX/org.db` (removed afterwards), the **SPEC §7.2 test org key** (`key_id 1`, public half `d75a98…511a`), and a stub uplink for the heat proxy. |
| Deps | Zero. `node:test`, `node:crypto`, `node:http`, global `fetch`. |
| Self-check | A second test, `harness self-check`, runs **even while the service is missing**: it reproduces the SPEC §7.1 worked preimage byte-for-byte, re-derives the §7.2 `src_id`, and checks the frame builders/reason strings against `core/reports`. A skip therefore cannot hide a broken harness. |
| Blocks | Three top-level tests: the desk contract suite, the always-on self-check, and the device contract suite (§8). Each boots its own instance with its own temp DB, so a defect in one cannot leak into the other. |
| Contract version | The assertions track **spec v2 ("RULED")** on `docs/organizer-platform-spec` (device: 55-byte enroll preimage, bearer = install pubkey hex, four routes only, no `/device/v1/heatmap`). |

### Why the harness adapts instead of just failing

The frozen contract pins some surfaces and leaves others `[OPEN]`. If the harness hard-coded one
spelling, a single renamed route would mask ~30 real checks. So it **discovers** the implementation's
spelling, records every difference in a deviation list, keeps measuring the *behaviour*, and then
fails **once, loudly**, with the full list (test `contract surface: every route the frozen contract
pins is served as documented`). Behaviour checks that cannot be measured on a given build
skip **with a reason** and are listed as `UNCOVERED` here.

---

## 2. Boot contract (what the service under test must expose)

The harness boots the service through one of these; documented in `/health`-independent terms so a
new implementation knows what to provide. `server/org/server.mjs` must export **one** factory —
`createOrgServer` (preferred), `createOrgService`, `startOrgServer`, `createServer` — accepting a
single options object and returning an `http.Server` (or `{port}` / `{server, close}`):

```js
createOrgServer({
  port: 0,                        // 0 = pick a free port
  dbPath,                         // temp SQLite file for tests
  orgSeedHex,                     // 32-byte Ed25519 seed (signs RESOLVE + announcements)
  orgKeyId,                       // 1..8
  deskUsers: [{ user, role, pass }],
  deskToken,                      // pre-seeded lead bearer token (a fresh DB has no users)
  heatUpstreamUrl,                // stub uplink base URL
  heatOrganizerToken,             // HEAT_ORGANIZER_TOKEN for upstream POST /organizer
})
```

The same values are also passed through env aliases (`ORG_PORT`, `ORG_DB_PATH`, `ORG_SIGNING_SEED_HEX`,
`ORG_SIGNING_KEY_ID`, `ORG_DESK_USERS`, `ORG_DESK_TOKEN`, `ORG_HEAT_URL`, `HEAT_ORGANIZER_TOKEN`, …), so a
CLI-first implementation works through a spawn fallback that parses the listen port from stdout.

Escape hatches: `ORG_QA_BASE_URL` (test an already-running instance) and `ORG_QA_ENTRY` (alternate
entry module).

---

## 3. What the harness proves

Each item is one `node:test` subtest. Verdicts are for `origin/feat/org-backend @ 48f1709`, measured
2026-12-13 on Node v22.23.4 (see §5 for the run).

| # | Contract item | Source | Verdict |
|---:|---|---|---|
| 1 | Boots on a random port, temp SQLite, test org key | this doc §2 | **PASS** |
| 2 | `cache-control: no-store` + `x-content-type-options: nosniff` on every response | spec §4 | **PASS** |
| 3 | Desk `401 {"error":"unauthorized"}` without / with a bogus token | spec §3, msg 7313 | **PASS** |
| 4 | Desk login with correct scrypt credentials → session token, role, expiry | spec §6 #1 | **PASS** (route/spelling deviations, see §4) |
| 5 | Wrong password / unknown user → `401` | msg 7313 | **PASS** |
| 6 | `403 {"error":"forbidden"}` on a role-gated write (lower role) | msg 7313 | **PASS** (gate found on user provisioning) |
| 7 | Unknown path → `404 {"error":"not_found"}` | spec §4 | **PASS** |
| 8 | Wrong method → `405 {"error":"method_not_allowed"}` **+ `Allow`** | spec §4 | **PASS** |
| 9 | Body > 256 KiB → `413 {"error":"body_too_large"}` | msg 7313 | **PASS** |
| 10 | Bad JSON → `400 invalid_json`; empty body → `400 empty_body` | spec §4 | **PASS** |
| 11 | `POST /device/v1/enroll` → install token; bad bodies `400` | msg 7313 | **PASS** (proof scheme undocumented, see §4) |
| 12 | Real LOW-6 REPORT frame accepted, `msg_id` echoed, frame echoed verbatim in `frames[]` | spec §5.1 | **PASS** |
| 13 | Malformed frame hex → `400` | spec §4 | **PASS** (error code spelling differs) |
| 14 | Duplicate `msg_id` idempotent: `accepted:true`, no double count, one record | spec §5.1 | **PASS** |
| 15 | `category` 10 and 255 rejected with the core reason `category` | spec §8.2 | **PASS** |
| 16 | Frame with lat/lon outside `43.945..43.985 / 28.610..28.665` rejected (`out_of_bounds`); inclusive edges accepted | LOW-6 §2.2 | **PASS** |
| 17 | `ttl_sec` ≠ category TTL rejected with reason `ttl` | LOW-6 §2.4 | **PASS** |
| 18 | One vote per device **and first vote wins** (later contrary vote not counted) | LOW-6 §4.2, spec §9 #2 | **FAIL** — a later contrary vote *replaces* the first (`yes` 2 → 3) |
| 19 | Reporter's own vote ignored | LOW-6 §4.2 | **PASS** |
| 20 | Threshold **3** reached exactly, still `active` at 2 | spec §8.2 | **PASS** |
| 21 | Threshold **10** reached exactly, still `active` at 9 | spec §8.2 | **PASS** |
| 22 | Threshold **25** reached exactly, still `active` at 24 | spec §8.2 | **PASS** |
| 23 | Auto-expire when `No > Yes + 1` | LOW-6 §4.4 | **PASS** |
| 24 | TTL expiry (stale report never renders live) | LOW-6 §4.4 | **PASS** (rejected up front, reason `expired`) |
| 25 | `GET /device/v1/reports/active` shape exactly `{server_time, reports[], frames[]}`, 9-key records, `lat`/`lon` 6-dp **strings**, `?since=` filter | spec §5.2 | **PASS** |
| 26 | Device isolation: a device token cannot read `/org/v1/*`; a desk token cannot post frames | spec §6 | **PASS** |
| 27 | Resolve emits a real LOW-6 RESOLVE frame (`key_id 1..8`, `ttl 21600`, `src_id = SHA-256(org_pk)[0..8]`) that reaches devices in `frames[]` and verifies against the public key | spec §6 #4, §7 | **FAIL** — see §4.1 (the RESOLVE frame is signed and returned to the desk but never reaches `frames[]`) |
| 28 | Resolve idempotent per `report_id` (no second frame) | spec §6 #4 | **PASS** |
| 29 | Dismiss sets a dismissed state; unknown id `404`; invalid action `400` | msg 7313 | **PASS** (body spelling differs) |
| 30 | Announcement publishes a signed BCAST frame that verifies against the org public key (`src_id`, `key_id 1..8`, SPEC §7.1 preimage) | spec §6 #6, §7 | **PASS** (stage-update kind `0x02` only) |
| 31 | Alert announcement (BCAST kind `0x01`, text body) publishable | spec §5.3, §6 #6 | **FAIL** — only `stage_update` bodies are accepted |
| 32 | Desk announcement history `GET /org/v1/announcements?since=` | spec §6 #7, msg 7313 | **FAIL** — route absent |
| 33 | Device announcement feed returns the **same signed bytes** as the desk artifact | spec §5.3 | **PASS** |
| 34 | Device announcement feed honours `?since=` | spec §5.3 | **FAIL** — parameter ignored |
| 35 | Announcement `audience` recorded / filtered | msg 7313 | **FAIL** — `audience` is rejected as `unknown_field` |
| 36 | Desk heat proxy: desk fetches the upstream itself, frame verifies, payload carries `zones[]` | spec §6 #9, msg 7313 | **FAIL** — proxy works and the frame verifies, but the payload is the raw uplink envelope (no `zones[]`) and the route is `/org/v1/heatmap` |
| 37 | Desk zone override `POST /org/v1/heat/{zone_id}` reaches uplink `/organizer` with `HEAT_ORGANIZER_TOKEN` | spec §6 #8 | **FAIL** — route absent, so the desk cannot steer the heatmap |
| 38 | `GET /org/v1/venues` (bundled MAP-v1 POIs) + `PATCH /org/v1/pois/{id} {status}` | spec §6 #10, msg 7313 | **FAIL** — both routes absent |
| 39 | `GET /org/v1/whoami` (signer `key_id` + fingerprint) | spec §6 #11 | **FAIL** — route absent |
| 40 | `409` conflict | spec §4, msg 7313 | **UNCOVERED** — `409 duplicate_report` is never produced: a re-used `report_id` is accepted idempotently (first write wins), which the harness allows as the other documented reading. Source uses `409` for `own_report` / `already_resolved` / `expired` vote rejections; the harness does not pin those. |
| 41 | `429 {"error":"rate_limited"}` — device 3 REPORTs / 600 s, desk 120 req/min/token | LOW-6 §4.1, msg 7313 | **PASS** (4th device report `429`; desk `429` observed) |
| 42 | Surface as a whole: every route served under its documented spelling/body | spec §6, msg 7313 | **FAIL** — 17 deviations, §4.2 |

---

## 4. Delta against `origin/feat/org-backend @ 48f1709`

Run: **34 pass / 7 fail / 2 skipped** (43 tests, 3.2 s, Node v22.23.4, port 34775, temp SQLite).
The implementation's own `server/org/server.test.mjs` is green (15/15, 1.1 s) — it tests what the
author built, not what the contract pins. Both files together complete in 3.2 s; the >240 s hang
reported earlier did **not** reproduce on this commit (see §6).

### 4.1 Behavioural defects (fix before exposing the desk)

1. **`first vote wins` is not enforced** (LOW-6 §4.2, spec §9 #2). `POST /device/v1/frames` with a
   vote *updates* an existing `(report, voter)` row when the value differs, so a device flips its
   vote: observed `yes` 2 → 3 after a `No → Yes` flip. The rule is "first wins"; the reference
   `core/reports/report.mjs` `ReportStore` returns `duplicate_voter` and never mutates.
2. **A resolution never reaches the devices.** `PATCH` resolve signs a correct RESOLVE frame and
   returns it to the desk (`resolution_frame_hex`), but `GET /device/v1/reports/active` serves the
   **report** frame instead of the resolution frame: the query filters on `resolution_frame IS NOT NULL`
   yet selects `frame_hex` (`server/org/server.mjs`, the `.concat(all(db, 'SELECT frame_hex FROM reports
   WHERE resolved_at IS NOT NULL AND resolution_frame IS NOT NULL …'))` block). Phones therefore never
   learn that a report was resolved, which is the whole point of §6 #4.
3. **Announcement alert (kind `0x01`) cannot be published.** Only `{type:"stage_update",…}` is accepted;
   the documented bodies (`{title,body,priority,audience,expires_ts}` per msg 7313, `{kind:"alert",text}`
   per spec §6 #6) are rejected. Alert banners are a v1 requirement, so the desk can currently publish
   stage updates and nothing else.
4. **`audience` is rejected** as `unknown_field:audience`, so zone scoping (§15.12 / msg 7313) does not
   exist at all.
5. **`?since=` is ignored** on `GET /device/v1/announcements`, so an offline phone re-downloads the same
   five announcements every poll (the doc pins `created_at + ttl + 300` retention and a `since` filter).
6. **The desk heat payload has no `zones[]`.** It is the raw UPLINK-API envelope plus `cached` /
   `stale_reason`; the desk is pinned to `{snapshot_at, ttl_sec, zones:[{zone_id,level,reporters}], frame_hex}`.
   The signed frame does pass through and verifies, which is the important half.

### 4.2 Surface deviations (all reported by the harness in one failing test)

| Area | Contract pins | This build |
|---|---|---|
| desk session | `POST /org/v1/session {user,pass}` → `{token,role,expires_ts}` | `POST /org/v1/login {username,password}` → `{token,role,expires_at}` |
| session token | opaque 32-byte **hex** | 43-char **base64url** |
| login failure | `401 {"error":"unauthorized"}` | `401 {"error":"invalid_credentials"}` |
| desk logout | `DELETE /org/v1/session` | `POST /org/v1/logout` |
| resolve | `PATCH {status:"resolved"}` or `POST …/resolve` | `PATCH {action:"resolve"}` |
| dismiss | `PATCH {status:"dismissed"}` | `PATCH {action:"dismiss"}` |
| heat read | `GET /org/v1/heat` | `GET /org/v1/heatmap` |
| heat write | `POST /org/v1/heat/{zone_id}` | absent |
| venues / POIs | `GET /org/v1/venues`, `PATCH /org/v1/pois/{id}` | absent |
| whoami | `GET /org/v1/whoami` | absent |
| desk announcements | `GET /org/v1/announcements?since=` | absent |
| announcements write | alert body (`0x01`) or `{title,body,…}` | stage-update body only |
| malformed frame | `400 {"error":"frame_hex_invalid"}` | `400 {"error":"bad_frame","reason":"frame_hex"}` |
| enrollment | `{install_pubkey, proof}` | `{install_pubkey, ts, sig}` (domain-separated PoP, undocumented) |

### 4.3 Behaviour that conforms and should not be "fixed" while closing the list

Edge cases where the contract admits more than one reading, verified as conformant:

- **TTL expiry**: the service refuses a stale REPORT frame up front (`400`, reason `expired`) instead of
  storing it already-expired. Both readings satisfy "a report past its TTL is never live".
- **Idempotent duplicate**: a re-posted frame answers `{accepted:true, msg_id, duplicate:true}` — the
  contract's reading; no `409`.
- **Bbox edges** are accepted (inclusive), as LOW-6 §2.2 requires.
- **Frame body cap**: the service enforces **4096 B** (contract §4 generic cap) rather than the 256 KiB
  of msg 7313 — stricter, so the harness's >256 KiB check passes either way. Worth aligning when the
  announcement bodies land, since 500-byte bodies plus envelope fit comfortably in 4 KiB.
- **Own vote** answers `409 {"error":"own_report"}` instead of a silent `200`; the vote is correctly not
  counted, so the harness accepts both.

---

## 5. What the harness cannot prove

Stated plainly, because a green run must not be read as more than it is:

1. **No real Cloudflare, TLS, nginx or systemd.** Everything runs against a loopback `http.Server` on a
   random port. `deploy/org/` (unit, vhost, `install.sh`) is not exercised; `CF-Connecting-IP` trust,
   HTTP/2, HSTS, certificate handling and proxy behaviour are out of scope.
2. **No real device hardware.** Devices are simulated Ed25519 key pairs; BLE relay, hop traces beyond
   hop 0, GPS gating (`fix ≤ 2 min`, accuracy `≤ 30 m`) and the 50 m "still valid?" prompt are not tested.
   Nothing proves Kotlin/Swift clients interoperate — only that the server's bytes verify against the
   shared reference implementation.
3. **No clock control.** TTL/expiry tests move `created_at`, not the server clock, so a build with a
   wrong clock or a fake-time bug would slip through.
4. **No persistence/restart proof.** The temp SQLite DB is deleted; WAL durability, restart recovery,
   retention (`reports 7 days then aggregate`, `audit 30 days`) and the "no IP + payload logs" rule are
   asserted nowhere. A fresh DB also means user provisioning/bootstrap is exercised, not migration.
5. **No concurrency or load proof.** Requests are sequential. Races between vote insertion and report
   insertion (pending-vote buffer, cap 1024), the per-IP edge limits and the desk `120 req/min` under
   real concurrency are unmeasured.
6. **Rate limits are proven to exist, not to be correct.** The harness asserts a `429` appears, not the
   exact window arithmetic for every counter.
7. **`409 duplicate_report`** is `UNCOVERED` (see #40): the contract names it, the implementation prefers
   the idempotent reading, and the harness accepts both rather than inventing a rule.
8. **Privacy invariants are not enforced by any assertion.** The harness checks that report frames carry
   no free text *implicitly* (the 44-byte payload has nowhere to put it) and that desk annotations are
   absent from the wire, but it cannot prove the server logs nothing, joins nothing, or that
   `deskReportWindowSec`/retention behave. Those need review, not tests.
9. **Only the pinned surface is checked.** Extra routes the implementation offers (`/org/v1/users`,
   `/org/v1/health`, `/org/v1/heatmap`) are used as fixtures where useful, but their behaviour is not
   verified — and being outside the contract, they are not a conformance criterion either.

---

## 6. Notes on hangs and CI

- `node --test server/org/*.test.mjs` from a clean worktree at `48f1709`: **58 tests in 3.2 s**
  (15 author + 43 harness). The earlier `>240 s` hang did not reproduce; the harness itself is
  independent of it, and its own lifecycle guarantees are explicit — the stub upstream answers
  `connection: close` and `closeAllConnections()` runs before `server.close()`, so a keep-alive socket
  cannot keep `close()` pending, and every cleanup step is time-boxed (`bounded()`, 5 s).
- The harness never binds a fixed port, so parallel CI jobs and a developer's local service cannot collide.
- CI: the `fixtures` job runs `node --test server/org/conformance.test.mjs`. `server/` was added to that
  job's path filter, because `server/heatmap` tests already lived there but a `server/`-only change did
  not trigger the job. While `server/org/server.mjs` is absent the step reports **skipped-with-reason**
  in the run summary — checkout the job log if you see a green step and expect it to have run.

## 7. When the deviations are fixed

Re-run `node --test server/org/conformance.test.mjs`. The target state is **0 deviations** in the
`contract surface` test and **no FAIL rows** in §3. Anything that becomes `UNCOVERED` should move to
PASS (by adding the assertion) or be documented here as accepted — do not delete a check to make the
suite green.

---

## 8. Device surface — `/device/v1` (task `1d93e33b`)

Independent gate for the phone teams writing against `/device/v1` (`feat/org-ios-frames @ aa9fbd9`,
`feat/org-android-frames`). Same file, same boot machinery, same frame builders as the desk half.

**Two runs matter, and both are part of the gate.** The same command is run in both situations:

| Situation | Result | Reads as |
|---|---|---|
| **ORG-BACKEND absent** (this branch on its own, i.e. landed before the service) | `# tests 9 · pass 7 · fail 0 · skipped 2` | Both contract suites **skip with a reason**; only the self-check runs. Safe to land ahead of the service — and it can **never** pass silently. |
| **ORG-BACKEND present, current** (`origin/feat/org-backend @ ba73a3d`, D4: the `/org/v1/{login,logout,whoami,heatmap}` aliases are gone) | `# tests 62 · pass 62 · fail 0 · skipped 0 · 6.0 s` | **GATE GREEN.** Every item in §8.1 passes, plus the D4 removal pin below. |
| ORG-BACKEND present, historical (`049339c`) | `# tests 61 · pass 56 · fail 5 · skipped 0` | The five device-side defects this document reported, all since closed. |
| **Negative control**: the PRE-D4 suite against `ba73a3d` | `# tests 61 · pass 56 · fail 5` | The five D4 edits are load-bearing, not added tolerance. |
| **Negative control**: this suite against `049339c` (the aliases still exist) | `# tests 62 · pass 52 · fail 10` | The D4 route-removal pin bites: `POST /org/v1/login` answers `200 {token, role, …}` there. A pin that cannot fail is decoration. |

Measured with Node v22.23.4, a random port, a temp SQLite db and the SPEC §7.2 test org key.

The desk suite, the self-check and the whole `/device/v1` surface are **green on `ba73a3d`**: every
defect this document reported against `48f1709` (§4) and `049339c` (§8) is closed. §8.1 is kept as the
historical table it was measured on, with the current verdict added per row.

### 8.1 Verdict table

| # | Contract item | Source | Verdict @ `049339c` (historical) |
|---|---|---|---|
|---:|---|---|---|
| 1 | Enroll preimage is exactly `"linkup-device-enroll-v1"`(23) ‖ `pubkey`(32) = **55 bytes**, Ed25519 pure, **no timestamp/nonce/header** | spec v2 §5.0 [RULED] | **FAIL** — the service still demands `ts` and verifies a timed 56/59-byte preimage: the RULED body answers `400 {"error":"ts_out_of_range"}` |
| 2 | Valid enroll answers `201 {"enrolled":true,"install_pubkey":"<64 hex>"}` and the **bearer IS the pubkey hex** | §5.0 | **FAIL** — it mints an opaque `{"token","expires_at"}`; `Authorization: Bearer <install_pubkey>` is rejected |
| 3 | Re-enrolling the same install key is idempotent | §5.0 | **UNCOVERED** — unreachable until 1/2 land (no successful RULED enroll to repeat) |
| 4 | Wrong preimage, wrong key and malformed enroll inputs are refused (`invalid_install_pubkey` / `invalid_signature` / `bad_signature`) | §5.0 | **PASS** (every bad enroll is refused with a documented code) — the *exact* per-case codes are **UNCOVERED** until 1 lands, because `ts` is validated first |
| 5 | A real LOW-6 REPORT frame from `core/reports/report.mjs` is accepted with `{"accepted":true,"msg_id":"<hex>"}` | §5.1 | **PASS** |
| 6 | A duplicate frame is idempotent — same `msg_id`, **never 409** | §5.1 | **PASS** |
| 7 | Invalid hex, truncated frame, wrong signature → `400 frame_hex_invalid` | §5.1 / task | **PASS** (rejected; the code is spelled `bad_frame` + `reason`, recorded as a deviation) |
| 8 | Category **10..255 all rejected** (246 codes, exhaustive) | LOW-6 §2.2 | **PASS** — 246/246 answered `400`, none accepted |
| 9 | Coordinates outside lat `43.945..43.985` / lon `28.610..28.665` rejected (reason `out_of_bounds`) | LOW-6 §2.2 | **PASS** (five probes: N/S/E/W + far away) |
| 10 | `GET /device/v1/reports/active` exact shape `{server_time, reports[{…9 keys…}], frames[]}` with `lat`/`lon` **6-dp strings** | §5.2 | **PASS** |
| 11 | `frames[]` carries the exact frames that produced the reports | §5.2 | **PASS** |
| 12 | **The signed RESOLVE frame appears in `frames[]` after a desk resolve** | §5.2 / §6 #4 | **PASS** — the worst `/org` defect (a resolve nobody could see) is fixed; verified by decoding the frame out of the feed (`key_id 1`, `ttl 21600`, `src_id 21fe31dfa154a261`) |
| 13 | `?since=` on the active feed | §5.2 | **PASS** |
| 14 | `?since=` on the device announcement feed | §5.3 | **PASS** |
| 15 | Announcement audience filtering (zone scoping) | §5.3 / task | **PASS** via `?zone=` `(zone 7 announcement reaches a zone-7 reader, not a zone-9 reader)` |
| 16 | Announcement `priority` 0..2 in the publish body, end to end | §6.1 / task | **FAIL** — the RULED body is refused with `400 {"error":"unknown_field:priority"}` (the alert branch whitelists only `kind,text,audience,expires_ts`); priority 0..2 *is* carried end to end via the legacy `{title,body,priority}` spelling |
| 17 | Announcement frame verifies against the org public key | §7 | **PASS** |
| 18 | Unknown extra keys in the publish body are tolerated | task | **PASS** |
| 19 | Device announcement envelope is `{server_time, announcements[…]}` | §5.3 | **FAIL** — the envelope has only `announcements` |
| 20 | A desk token cannot `POST /device/v1/frames` | §6 | **PASS** |
| 21 | An install token cannot `PATCH /org/v1/reports/{id}` (or read any `/org/v1` route) | §6 | **PASS** |
| 22 | An install cannot post a frame signed by a **different** install key | §3 (one identity: install key = anonymous reporting key = HEAT `install_pubkey`) | **FAIL** — device A's bearer successfully posted a frame signed by device B (`200 {"accepted":true}`) |

Counted at `049339c`: **18 PASS · 4 FAIL · 1 UNCOVERED** (item 3), plus the exact per-case enroll codes
(item 4) as a sub-item once the RULED enroll lands.

**Counted at `ba73a3d`: 22 PASS · 0 FAIL · 0 UNCOVERED**, and the suite is 61/61 with no deviations
reported by the device surface. The four historical failures closed as follows:

| # | Closed by | Evidence in the current run |
|---:|---|---|
| 1, 2, 3 | the ruled enroll (56-byte `"linkup-org-enroll-v1" ‖ ts ‖ pubkey`, validated before the signature; `201 {enrolled, install_pubkey}`, bearer = pubkey hex, no minted token) | a valid install answers 201 with `install_pubkey` echoed, `Bearer <install_pubkey>` reads `/device/v1/reports/active` 200, re-enroll is idempotent |
| 16 | `priority` accepted on the ruled alert body | priorities 0..2 published and read back from the device feed; `priority 3` still `400 invalid_*`, now probed directly instead of through the happy-path helper (see §8.4) |
| 19 | `server_time` in the device announcement envelope | envelope is `{server_time, announcements[…]}` |
| 22 | the install-key binding on frame posts | device A's bearer posting a frame signed by device B is refused |

**The removal is pinned, not merely avoided.** Deleting the probes for the superseded routes made the
suite silent about them, which teaches the alias to the next reader. Instead, one subtest now asserts
that `POST /org/v1/login`, `POST /org/v1/logout`, `GET /org/v1/whoami` and `GET /org/v1/heatmap` all
answer `404 {error:"not_found"}` — a `405` with `Allow` would mean the route came back under another
verb, which is why the status is checked and not just the absence of a 200. It fails against `049339c`
(see the control row above), so it is a gate rather than a comment.

**The two enroll shapes are a dated bridge, decided — not drift.** `ba73a3d` accepts both preimages:
the RULED 56-byte timed form *and* the pre-ruling 55-byte `"linkup-device-enroll-v1" ‖ pubkey` form,
"so a client that sends an informational `ts` next to a 55-byte preimage is not locked out
mid-rollout". The ruling (lead, task `6ce0c5d6`) is to keep both **through the rollout** because both
forms still prove possession of the install key — refusing a shipped client mid-event to tidy a
preimage is the wrong trade — and to tighten to **RULED-form-only after the event**. That decision is
supposed to carry an end date in §5.0 of the spec and in a `server/org/server.mjs` comment; as of doc
`011b7f4` it reads as a bridge but is **not yet dated**, which is the open follow-up.

This suite's stance, which must not soften: `D1` proves the two forms are *distinct messages* (domain
separation — a signature over one never verifies the other), the enroll item proves the **documented**
client works end to end, and `tools/e2e/platform_rehearsal.mjs` `SEED-1`/`SEED-2` compare the server's
own `enrollTimedSignedBytes`/`enrollContractSignedBytes` bytes against the pinned doc. Nothing here
asserts the legacy form as the contract; when the bridge is retired, only the tolerance tests change.

### 8.2 The three defects, precisely

1. **Enroll is still the pre-v2 handshake** (§5.0 [RULED]). The build signs/verifies
   `"linkup-org-enroll-v1" ‖ ts(4) ‖ pubkey(32)` and mints an opaque token. The RULED contract is a
   **55-byte** domain-separated proof (`"linkup-device-enroll-v1" ‖ pubkey`) with **no timestamp**, and
   the bearer token is the install pubkey hex itself. Impact: both phone teams will implement the RULED
   handshake and get `400 ts_out_of_range`. This is the single highest-value fix.
2. **`priority` is not accepted on the alert publish body** (§6.1). `validateAnnouncement` allows only
   `kind, text, audience, expires_ts` on the `kind:"alert"` branch, so the RULED body
   `{"kind":"alert","text":…,"audience":…,"priority":0}` is rejected. Impact: the desk cannot set a
   priority on an alert (it can only via the legacy `{title,body}` spelling), and the device feed then
   carries `priority` only for those.
3. **No install-key binding on frame posts** (§3). A valid install token may post a frame signed by any
   key. LOW-6/§3 define one identity per install (the reporting key *is* the install key), and the
   server's own comment claims the check exists. Impact: one compromised install can forge reports for
   every other install, which defeats the 3-reports/600 s per-reporter budget and the vote dedup.

Plus one envelope detail: `GET /device/v1/announcements` omits `server_time` (§5.3) — cosmetic, but a
client that clocks its `?since=` cursor from it has nothing to read.

### 8.4 Two assertions that changed meaning in D4, and why

D4 removed `/org/v1/{login,logout,whoami,heatmap}`. Removing the probes for them is mechanical; two
edits are not, and they are recorded here because each one moves what the suite is measuring.

1. **The auto-expire assertion reads `state` first, `status` as the fallback** (§6.3). A desk row now
   carries two independent facts: `state` = the LOW-6 lifecycle (`active | escalated | resolved |
   expired`, read-only) and `status` = the organizer workflow (`new | ack | resolved | dismissed`).
   The assertion is about the lifecycle, so `entry.state ?? entry.status`. Status-first compared a
   workflow word with a lifecycle word on every row, which is the same split defect the platform
   rehearsal reports as `UI-2b` on the desk side.
2. **The `priority: 3` rejection is probed with a direct `ctx.post`, not through `publish()`.** The
   suite's `publish()` is the *happy-path* helper: on any non-2xx it records an "announcement publish
   body" deviation **and retries with the legacy `{title, body, priority}` spelling**, returning the
   retry's response. Probing a deliberate rejection through it therefore measured the legacy retry, not
   the ruled body, and manufactured the very deviation it then reported. Android also clamps junk
   priorities to 0 by ruling, so a phone never sends `priority: 3` — what remains to assert is that the
   **desk route** refuses it, which is what the direct probe checks (`400` + `invalid_*`).

### 8.3 What the device harness deliberately does **not** assert

- **`frames[]` visibility — RULED.** An earlier reading of "device A cannot see device B frames" would
  forbid A from receiving B's frames, but §5.2 makes `frames[]` the **shared convergence feed**, which is
  what makes `yes`/`no` exact instead of "~N". The harness asserts the **positive** (A *does* receive B's
  frames) and enforces isolation on **identity** (A cannot post *as* B, item 22). The lead ruled on
  `1d93e33b` that this is the correct reading — **shared feed, isolation = identity, confirmed** — so
  per-device visibility is not a defect and would need a `SPEC_CHANGE` to §5.2, not a test edit.
- **`/device/v1/heatmap`.** §5.4 [RULED] removes it; phones read the uplink's `/heatmap`. The harness
  would report it as a deviation if the service added it.
- **Reacting to BLE.** Devices are simulated keys: hop traces beyond hop 0, the 50 m "still valid?"
  prompt and GPS recency gating are not exercised. See §5 for the full "cannot prove" list.
- **Clock control.** Expiry is provoked with `created_at`, not a fake server clock.
