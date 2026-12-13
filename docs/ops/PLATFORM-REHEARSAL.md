# PLATFORM-REHEARSAL — the real organizer desk against the real org server

`tools/e2e/platform_rehearsal.mjs` (node ≥ 22, zero dependencies, no npm install, no app build).

Everybody else tests one half of the organizer platform:

| suite | what it exercises | what it cannot see |
| --- | --- | --- |
| `server/org/*.test.mjs` (ORG-BACKEND) | the org server's routes, called in-process | whether a browser can talk to them |
| `organizer-web/*.test.js` (ORG-WEB-DESK) | the desk's `api.js` / `domain.js` / `poll.js` against a stub | whether the real server answers the way the stub does |
| `server/org/conformance.test.mjs` (independent) | the frozen contracts, function by function | the desk, the browser, CORS |

This rehearsal closes the last gap: **the real desk, in a real browser, against the real server, with the
HTTP exchange captured on the wire.** Both halves are unmerged branches, and they can still be driven
together today because the desk talks to the server over plain HTTP and accepts an API-base override
(`organizer-web/domain.js` → `resolveApiBase`, the `?api=` query parameter). Nothing is merged,
nothing is checked out over anything, no branch is patched.

---

## 1. The command

```bash
export TMPDIR=$HOME/.cache/tmp   # never /tmp on this workstation
node tools/e2e/platform_rehearsal.mjs \
  --org=$HOME/.cache/wt-orgqa-verify2 \
  --web=$HOME/.cache/wt-web-desk
```

Both `--org` / `--web` are worktrees: the first of `feat/org-backend`, the second of
`feat/org-web-desk`. They can be the same directory once both branches are merged
(`--org=. --web=.`), which is the form this should take after the merge.

| flag | default | meaning |
| --- | --- | --- |
| `--org=<dir>` | `~/.cache/wt-orgqa-verify2`, then `~/.cache/wt-uplink-deploy`, `~/.cache/wt-orgbackend` | worktree that holds `server/org/server.mjs` + `core/reports` |
| `--web=<dir>` | `~/.cache/wt-web-desk`, then `~/.cache/wt-orgweb` | worktree that holds `organizer-web/` + `fixtures/` |
| `--out=<dir>` | `artifacts/e2e/<utc-stamp>/` (git-ignored) | screenshots + `rehearsal-report.json` |
| `--chrome=<path>` | playwright's `chromium-1259`, then `/usr/bin/ungoogled-chromium`, `chromium`, `google-chrome` | browser binary |
| `--timeout-ms=<n>` | `240000` | watchdog: the run is stopped and reported, not left hanging |
| `--keep` | off | keep the temp SQLite db and the Chromium profile |

Exit codes: **0** every assertion passed · **1** at least one assertion failed · **2** the rehearsal
could not run (missing worktree/file, no Chromium). Exit 2 prints `CANNOT RUN` with the reason and is
*not* a pass — nothing was verified.

What the command does, in order:

1. boots `server/org` (`createOrgServer`) on a **random port**, a **temp SQLite db** under `$TMPDIR`,
   and the **SPEC §7.2 test key** (`9d61b1…7f60`, key_id 1), with an `ORG_DESK_TOKEN`-style bootstrap
   lead token generated per run;
2. starts a **HEAT-1 stub uplink** serving a real `HEATMAP` frame built by `core/heatmap/heatmap.mjs`,
   so the desk's heat panel is exercised through the server's proxy instead of failing 503;
3. provisions a scoped `organizer` account, then enrolls **four device identities** and posts their
   frames to `POST /device/v1/frames` — two real LOW-6 `REPORT` frames and five `VOTE` frames, all
   built by `core/reports/report.mjs` and signed by each device's own Ed25519 key. This is the "seeded
   report list": it is what a phone would have produced, not a fixture row;
4. serves the desk worktree over a throw-away static server and opens
   `organizer-web/index.html?api=<org origin>` in headless Chromium over the **DevTools protocol**
   (raw `WebSocket` + `fetch` from Node — no playwright, no puppeteer);
5. drives the flow: sign in → see the seeded reports → open one → try to resolve it → post an
   announcement → read the desk state back → poll again;
6. asserts on the **wire** (CDP `Network.*` events: every request/response the browser made to the org
   origin, including response headers and bodies), not on the desk's own opinion;
7. writes `rehearsal-report.json` (assertions, findings, the whole HTTP exchange, browser console) plus
   a PNG per step.

## 2. What it proves

Last recorded runs (twice in a row, identical verdicts): ORG-BACKEND `049339c`, ORG-WEB-DESK
`be0de79`, Chromium 160 headless, ≈5 s wall clock, **27/30 assertions passed, 3 failed,
0 uncovered**. The failure list is in §4.

| # | assertion | proves |
| --- | --- | --- |
| BOOT-1 | server boots, random port, temp db, SPEC §7.2 key | the run is hermetic and signed by the spec key |
| BOOT-2 | `GET /org/v1/health` → 200, `categories: 10` | the server is up and pins LOW-6's ten categories |
| SEED-AUTH-1 | `POST /org/v1/users` with a lead token → 204 | role-gated provisioning works before any browser runs |
| SEED-1 | enroll accepts `"linkup-device-enroll-v1" ‖ pubkey` (55 B, no timestamp) | **FAIL** — see F-1 |
| SEED-2 | the issued device token can call `POST /device/v1/frames` | the phone half of the API is reachable |
| SEED-REPORT-R1/R2 | a real `REPORT` frame is accepted, `msg_id` echoed, `duplicate: false` | `core/reports` bytes and the server decoder agree in both directions |
| SEED-VOTE-1 | 2 yes on a threshold-3 report stays `active`; the 3rd yes makes it `escalated` | thresholds land **exactly** at the boundary, per device counting |
| BOOT-3 | the desk worktree serves `index.html` with the login form | what the browser loads is the desk branch, not main's prototype |
| UI-1 | `#api-base` shows the injected org origin | `?api=` override works, so no reverse proxy is needed for the rehearsal |
| AUTH-1 | the login form posts `/org/v1/session`, gets a token, desk view appears | scoped sign-in end to end (scrypt + role chip) |
| UI-2 | both seeded report ids render as cards; `GET /org/v1/reports` was 200 | the desk's poller reads the real DTO |
| UI-2b | the escalated report is distinguishable (votes-pill tone / summary) | a threshold crossing is visible even though the desk calls it "New" (see F-3) |
| UI-3 | the detail panel opens with its status actions | report→action wiring |
| UI-4 | the desk offers **Resolve** for an active report | **FAIL** — see F-2 |
| UI-5 | the desk's Acknowledge reaches the server | **FAIL** — see F-3 |
| WIRE-1 | `PATCH /org/v1/reports/{id} {"status":"resolved"}` from the desk page → 200 + `resolution_frame_hex` | the route, the CORS path and the signing all work |
| WIRE-2 | that frame decodes as `resolve`, `report_id` matches, `src_id = SHA-256(org_pk)[0..8]`, signature verifies | the RESOLVE frame a phone will see is genuinely the organizer's |
| WIRE-3 | the same frame is inside `GET /device/v1/reports/active` `frames[]` | a phone can learn the report was closed (LOW-6 §6) |
| UI-6 | after a poll the card renders "Resolved" | the desk reflects server state it did not produce itself |
| ANNOUNCE-1 | the composer's `POST /org/v1/announcements` → 201 with `frame_hex` | the desk's payload (`title`/`body`/`priority`/`audience`/`expires_ts`) is accepted |
| ANNOUNCE-2 | the `BCAST` frame verifies against the org public key (`key_id` 1..8, `dst_id=ff…`, alert kind 0x01, body carries the title) | the announcement phones receive is signed and authentic |
| ANNOUNCE-3 | the desk shows the row with signature state `signed` | the desk's own verification agrees with the independent one |
| ANNOUNCE-4 | `GET /org/v1/announcements` returns the same `frame_hex` | history and publish agree byte for byte |
| HEAT-1 | `GET /org/v1/heat` → 200, `upstream_frame_verified: true`, 32 zones | the heat proxy verifies the HEAT-1 frame rather than trusting it |
| HEAT-2 | the desk renders those levels | the crowd panel is real data, not a placeholder |
| CATEGORY-1 | the desk's category control is exactly `0..9` | the desk speaks LOW-6 integers, no severity scale |
| CATEGORY-2 | no `severity` in any captured DTO or in the rendered DOM | LOW-6 §5 holds on the wire *and* on screen |
| CORS-1 | every browser API response carries `access-control-allow-origin` | the two origins really do talk cross-origin |
| HTTP-1 | no 5xx, no transport failure | nothing in the flow breaks or hangs |

## 3. What it does NOT prove

- **No phone.** Frames are built by `core/reports/report.mjs` in Node and posted over HTTP; Bluetooth
  transport, MTU chunking, the relay hop and the on-device store are untouched. A green rehearsal says
  nothing about the Android or iOS clients.
- **No hosted deployment.** Everything is `127.0.0.1` on ephemeral ports, plain HTTP. No TLS
  termination, no nginx, no reverse proxy, no `deploy/org/` compose file, no rate limiting at the edge.
  The production topology (desk served from the same origin, nginx proxying `/org/v1`) is *simulated*
  by the `?api=` override, and only that.
- **No real clock or TTL expiry.** The run lasts seconds; report TTL expiry, auto-expire, and the
  24 h token TTL are not exercised. The conformance suite covers those with an injected clock.
- **No identity privacy proof.** The desk never sees a reporter identity in the *response* it renders
  here, but that is a schema observation, not a privacy audit of the database or the logs.
- **No accessibility / visual regression.** The PNGs are evidence for a human; nothing compares them.
- **Not a merge gate.** A failure here is a *finding about the pair of branches*; the gate for the
  contracts themselves is `server/org/conformance.test.mjs` on `test/org-conformance-device`.

## 4. Findings from the recorded run (ORG-BACKEND `049339c` × ORG-WEB-DESK `be0de79`)

Each finding is a disagreement between two artifacts, not a bug in one file. Nothing was patched.

### F-1 — device enrollment does not use the frozen preimage (`SEED-1`, FAIL)

- Contract / clients: preimage `"linkup-device-enroll-v1" ‖ pubkey(32)` = **55 bytes**, no timestamp;
  the device then presents its install public key as the bearer.
- Server `049339c`: `400 {"error":"ts_out_of_range"}` for that body. It wants
  `"linkup-org-enroll-v1" ‖ ts(uint32 BE) ‖ pubkey(32)` (`enrollSignedBytes`) and answers
  `201 {token, expires_at}` with an opaque server-issued token.
- The rehearsal records the contract attempt **and** the fallback it used to seed the desk, so the
  verdict table is not silently produced by a shape the contract does not have.
- Owner: ORG-BACKEND (already on the backend's list: 55 B preimage + pubkey bearer).

### F-2 — the desk has no path from an active report to a RESOLVE frame (`UI-4`, FAIL)

- Contract: `PATCH /org/v1/reports/{id} {"status":"resolved"|"dismissed"}` is one of the two writes the
  desk may make, and an escalated LOW-6 report is exactly what an organizer resolves.
- Desk `be0de79`: `TRANSITIONS` offers `resolved` only from the desk's own `ack` state
  (`{new: [ack, dismissed], ack: [resolved, dismissed, new], …}`) and `WIRE_TO_DESK` maps
  `escalated → new`, so no wire state ever renders a Resolve button. Measured: an `active` report
  offers `[ack, dismissed]`; an `escalated` report also offers `[ack, dismissed]`.
- Consequence: through the browser UI, an organizer **cannot resolve a report**, so the platform
  cannot emit a RESOLVE frame at all. `WIRE-1`/`WIRE-2` show the server side is fine.
- Owner: ORG-WEB-DESK.

### F-3 — the desk PATCHes a status the server does not accept (`UI-5`, FAIL)

- Desk: the Acknowledge button sends `PATCH {"status":"ack"}`; the desk's own status vocabulary is
  `new | ack | resolved | dismissed`.
- Server: `400 {"error":"invalid_status"}` — it accepts only `resolved`/`dismissed` (the frozen
  spelling). The desk surfaces `The server rejected the request: invalid_status.`
- This is why F-2 is fatal rather than cosmetic: the only route into the desk's `ack` state is a write
  the server refuses, so the missing Resolve button can never be unlocked from the UI.
- Owner: both, but the fix belongs on whichever side the contract names — the desk's `ack` action has no
  wire counterpart today.

### Observation — the desk has no word for a threshold crossing (`UI-2b`, PASS with a caveat)

`WIRE_TO_DESK` maps `escalated → new`, so a report at 3/3 yes renders with the same "New" pill as a
fresh one; only the votes-pill tone and the "At threshold" summary count distinguish it. The assertion
passes because *something* marks it, but an organizer scanning status pills alone will not see it.

## 5. Reading the JSON when a step fails

```bash
jq '.summary' artifacts/e2e/<stamp>/rehearsal-report.json
jq '.assertions[] | select(.status != "PASS")' artifacts/e2e/<stamp>/rehearsal-report.json
jq '.findings' artifacts/e2e/<stamp>/rehearsal-report.json
```

- `sources.server` / `sources.desk` — the exact commit each half came from. A finding is only
  meaningful with both SHAs attached.
- `ports` — org server, desk static server, heat stub. The ports are random per run; nothing is
  implied about `8788`/`8793`.
- `assertions[]` — `{id, area, title, status: PASS|FAIL|UNCOVERED, detail}`. `UNCOVERED` means a
  prerequisite step failed so nothing was verified (e.g. `WIRE-2` after a failed `WIRE-1`); it is never
  a pass.
- `http_exchange[]` — one row per HTTP call, `origin` tells you who sent it:
  `runner` (this script), `browser` (captured by CDP from the real page: method, url, status,
  request body, response headers, response body), `browser-page` (a call this script issued *from* the
  page because the UI has no button for it — its response headers are CORS-filtered, so it is excluded
  from the header assertions).
- `browser_console[]` — page console errors and exceptions, including the 400 above.

To reproduce one step in isolation, `--keep` keeps the SQLite db and the Chromium profile under
`$TMPDIR/linkup-e2e-*`; the org server can then be started by hand on that db and driven with `curl`
using the token printed in `http_exchange`.

## 6. CI: deliberately workstation-only, and why

**Decision: the rehearsal does not run in `.github/workflows/ci.yml`.** Two reasons, both concrete:

1. **The two halves are not in `main`.** `main` has *an* `organizer-web/`, but it is the old
   prototype (`mock-service.js`, no `api.js`/`poll.js`/`labels.js`); the desk under test lives only on
   `feat/org-web-desk`, and `server/` on `main` holds only `server/heatmap`. A CI job would have to
   `git worktree add` two moving feature branches at run time — it would rehearse whatever those
   branches were at that moment, which is exactly the kind of flaky, unfalsifiable gate this repo has
   been avoiding.
2. **It needs a browser and a stable display-free Chromium.** The `fixtures` job runs `node --test`
   only. Installing/pinning a Chromium and driving CDP is a workstation-class dependency, and a
   `continue-on-error: true` job that nobody reads is decoration.

The rehearsal is meant to be run by a human (or a reviewing agent) at the two moments that matter: when
a contract change lands on either branch, and immediately before the merge of ORG-BACKEND + ORG-WEB-DESK.

**When both branches are merged**, this becomes a one-line CI step, because `--org=. --web=.` makes it
run against the single checkout:

```yaml
      # PLATFORM-E2E: the real desk against the real org server, in headless Chromium.
      # Non-blocking report: a failure here is a finding for a human, not a build stop.
      - name: Platform rehearsal (desk + org server, headless Chromium)
        continue-on-error: true
        run: |
          if [[ ! -f server/org/server.mjs ]]; then
            echo "::warning::ORG-BACKEND is not in this tree yet; the rehearsal cannot run."
            exit 0
          fi
          node tools/e2e/platform_rehearsal.mjs --org=. --web=. --out=artifacts/e2e
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: platform-rehearsal
          path: artifacts/e2e/
```

`tools/` is already in the `changes` path filter, so the `fixtures` job would run on a change to this
file; the snippet above is additive and can be dropped into that job's step list when the day comes.
