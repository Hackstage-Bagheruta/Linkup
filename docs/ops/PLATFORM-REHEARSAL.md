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
`feat/org-web-desk`. **They may point at the same checkout** — `--org=. --web=.` — which is the form
this takes once both branches are merged; it is exercised, not assumed (see §2.2).

| flag | default | meaning |
| --- | --- | --- |
| `--org=<dir>` | `~/.cache/wt-orgqa-verify2`, then `~/.cache/wt-uplink-deploy`, `~/.cache/wt-orgbackend` | worktree that holds `server/org/server.mjs` + `core/reports` |
| `--web=<dir>` | `~/.cache/wt-web-desk`, then `~/.cache/wt-orgweb` | worktree that holds `organizer-web/` + `fixtures/` |
| `--spec-doc=<path>` | `docs/ops/ORGANIZER-PLATFORM.md` in the org/desk tree, then `~/.cache/wt-org-spec-e4`, `~/.cache/wt-org-spec` | the pinned enroll contract to compare the server against (see §2.1) |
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

## 2. Two things this tool refuses to guess

### 2.1 The enroll preimage — read from the server and from the pinned doc, then compared

The harness does **not** carry the enroll domain string. For every run it:

1. asks the server for its own bytes: `ORG_CONSTANTS.enrollDomain` plus whichever preimage builder the
   module actually exports — `enrollTimedSignedBytes(ts, pubkey)` and `enrollContractSignedBytes(pubkey)`
   on `ba73a3d`, the older one-argument `enrollSignedBytes(pubkey)` on the `feat/org-reports-state-status`
   lineage, or the 2-arity `enrollSignedBytes` overload in between. It probes the module instead of
   assuming an arity, so the layout (`domain ‖ ts(u32 BE) ‖ pubkey` vs `domain ‖ pubkey`) is *derived*,
   never typed in, and the report says which form the server treats as primary;
2. finds every readable copy of `docs/ops/ORGANIZER-PLATFORM.md` — `--spec-doc`, the org/desk
   worktree, then the local spec worktrees — and parses §5.0's own preimage expression, preferring
   the expression over prose and flagging a copy whose declared byte count contradicts its own
   expression. Each copy is recorded with its **path and commit**, and whether the working tree
   copy is **dirty** (someone half-way through editing the ruling is precisely when a harness must
   not trust the file);
3. `SEED-1` fails when any copy disagrees with the server, and the message prints both layouts side
   by side. `SEED-2` then drives the documented shape end to end (preimage accepted, install pubkey
   honored as the bearer, no token minted) and says exactly which half is missing.

The tool never fetches. A ref-based copy is used only when no worktree copy exists, because a
silently fetched ref is a silently changed verdict — the resolved commit is printed every run.

### 2.2 Two worktrees *or* one checkout

`--org=. --web=.` runs the same rehearsal against a single tree that holds both halves, which is
the post-merge shape and the exact command in §6. It is verified: a tree assembled from
`git archive 049339c` plus `organizer-web/` from `be0de79` produced the identical verdict
(`28/31`, same three failures), with the header printing `desk worktree : same checkout
(post-merge mode)`.

## 3. What it proves

Last recorded run: ORG-BACKEND `ba73a3d` (alias-free), ORG-WEB-DESK `2c193d9`, pinned doc
`docs/organizer-platform-spec` `011b7f4` (v1.4), Chromium 160 headless, ≈4 s wall clock, 47 HTTP
exchanges, **31/31 assertions passed, 0 failed, 0 uncovered, 0 findings** — the platform question is
closed, and every finding in §5 is now closed at a named SHA.

One caveat that belongs next to that number: the same desk against `d418fc9`
(`feat/org-reports-state-status`) scores **29/31**, and both failures are enroll, not desk — that
lineage predates the ruled 56-byte preimage, so its *primary* form is the 55-byte legacy one and a
client built to the doc gets `401 bad_signature`. The merge order matters: `ba73a3d`, the tip of
`feat/org-backend`, is the backend this verdict is measured against.

| run | backend | desk | verdict |
| --- | --- | --- | --- |
| 1 | `049339c` | `be0de79` | 27/30 — enroll preimage (doc vs server), desk has no Resolve path, desk PATCHes `ack` |
| 2 | `049339c` | `be0de79` + doc `f33cfe4` | 28/31 — `SEED-1` flips green on the repinned doc, same two desk failures |
| 3 | `348b546` | `229a04c` | **30/31** — enroll (`SEED-1`, `SEED-2`, `SEED-3`), `UI-4`, `UI-5` all green; the only failure is `UI-2b`, the lifecycle `state` the desk still ignores |
| 4 | `348b546` | `badf334` (the desk branch **merged with main**, which is the one that lands) | **30/31**, identical failure — merging `main` into the desk does not change anything about the platform question, so F-5 travels with the branch |
| 5 | `ba73a3d` (D4: `/org/v1/{login,logout,whoami,heatmap}` removed) | `badf334` | **30/31**, identical failure. The alias removal costs the desk nothing: it only ever called the canonical spellings (`/session`, `/heat`, `/venues`, `/reports`, `/announcements`), and 22/22 cross-origin calls stayed 2xx |
| 6 | `ba73a3d` | `badf334` | **30/31** against pinned doc `011b7f4` (v1.4). `SEED-1`/`SEED-2` still pass — the v1.4 restructure of §5.0 (a shape table replacing prose) did not move the bytes — and `UI-2b` is now a cited violation of §6.3 rather than an observation |
| 7 | `ba73a3d` | `2c193d9` (the desk reads `state`) | **31/31, 0 failed, 0 uncovered, 0 findings**, twice. `UI-2b` passes: the escalated card renders "Escalated" and the strip reads `1 Escalated` = `counts.escalated` (`03-report-list.png`). Everything else unchanged |
| 7b | `d418fc9` (`feat/org-reports-state-status`) | `2c193d9` | **29/31** — same desk, and the two failures are enroll-only: that lineage's primary preimage is the 55-byte legacy form, so `SEED-1`/`SEED-2` report the doc/server disagreement. Measured to show the desk fix is backend-independent and the enroll fix is not |

| # | assertion | proves |
| --- | --- | --- |
| BOOT-1 | server boots, random port, temp db, SPEC §7.2 key | the run is hermetic and signed by the spec key |
| BOOT-2 | `GET /org/v1/health` → 200, `categories: 10` | the server is up and pins LOW-6's ten categories |
| SEED-AUTH-1 | `POST /org/v1/users` with a lead token → 204 | role-gated provisioning works before any browser runs |
| SEED-1 | every readable copy of the pinned enroll contract agrees with the server's own `enrollSignedBytes` bytes | **PASS** at doc `f33cfe4` (both sides: `"linkup-org-enroll-v1" ‖ ts ‖ pubkey(32)`, 56 B); at doc `ff6ffd9` it printed the disagreement instead of guessing — see F-1 |
| SEED-2 | enroll honors the documented contract end to end: documented preimage accepted, install pubkey honored as the bearer, no token minted | **PASS** at `348b546`: the 56-byte preimage is accepted, `Bearer <install_pubkey>` answers 200, and the 201 mints no token — see F-2 (closed) |
| SEED-3 | a device bearer can call `POST /device/v1/frames` (whichever bearer this server honors, fallback recorded) | the phone half of the API is reachable. Now reports `bearer = install-pubkey (documented)`, no fallback |
| SEED-REPORT-R1/R2 | a real `REPORT` frame is accepted, `msg_id` echoed, `duplicate: false` | `core/reports` bytes and the server decoder agree in both directions |
| SEED-VOTE-1 | 2 yes on a threshold-3 report stays `active`; the 3rd yes makes it `escalated` | thresholds land **exactly** at the boundary, per device counting |
| BOOT-3 | the desk worktree serves `index.html` with the login form | what the browser loads is the desk branch, not main's prototype |
| UI-1 | `#api-base` shows the injected org origin | `?api=` override works, so no reverse proxy is needed for the rehearsal |
| AUTH-1 | the login form posts `/org/v1/session`, gets a token, desk view appears | scoped sign-in end to end (scrypt + role chip) |
| UI-2 | both seeded report ids render as cards; `GET /org/v1/reports` was 200 | the desk's poller reads the real DTO |
| UI-2b | the desk renders the lifecycle from `state` (§6.3 "Desk lifecycle rendering [RULED]", doc `011b7f4`): every row's rendered state must match the wire `state` (state-or-`status` fallback) and the desk's "Escalated" counter must equal `counts.escalated` | **PASS** at `2c193d9` — see F-5 (closed) |
| UI-3 | the detail panel opens with its status actions | report→action wiring |
| UI-4 | the desk offers **Resolve** for an active report | **PASS** at `229a04c` (2b43ae7): every non-terminal state offers `[resolved, dismissed]` — see F-3 (closed) |
| UI-5 | the desk Resolve button writes `{status:"resolved"}`, is accepted, and **no** PATCH in the whole run carries `"ack"` | **PASS** at `229a04c` — see F-4 (closed) |
| WIRE-1 | a RESOLVE frame reaches the desk client — produced by the desk's own Resolve button when it has one, by the contract path only as a labelled fallback | the frame is the product's, not the harness's: last run reports `the desk Resolve button (browser) … emitted=true` |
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

## 4. What it does NOT prove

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

## 5. Findings

The `049339c` × `be0de79` pair is from run 1 in §3; run 3 is `348b546` × `229a04c`. Every finding
below was a disagreement between two artifacts — none of them was fixed by editing a branch from
this task.

### F-5 (CLOSED at `2c193d9`, e2c235fd) — the desk read the workflow status and ignored the LOW-6 lifecycle

**Pinned, not opinion:** doc `011b7f4` (v1.4) added §6.3 item 5 and a "Desk lifecycle rendering [RULED]"
paragraph that say exactly what `UI-2b` checks — a card carries the workflow chip **and** the lifecycle
badge, read from `state` with a `state`-or-`status` fallback, `escalated` and `expired` each with their own
presentation, neither normalised to "New", and the Escalated counter taken from `counts.escalated` rather
than recomputed from the page of rows. It closes with: *"a reviewer who sees only one state word on a card
should treat it as a defect, not as a wording preference."* Run 3/5 used doc `f33cfe4`, where the rule was
only implied by the server's own comment; on `011b7f4` this is a violation of a RULED paragraph.

- Server `348b546` (`server/org/reports.mjs` → `deskReportDto`) sends **two** fields per desk row and
  says so in a comment: `state` = `active | escalated | resolved | expired` (the LOW-6 lifecycle,
  read-only, recomputed from votes/TTL/RESOLVE frames) and `status` = `new | ack | resolved |
  dismissed` (the organizer workflow the desk writes), plus `counts.escalated`. Its comment ends:
  *"The desk card must show BOTH (workflow chip + lifecycle badge); mapping `escalated` onto "New"
  is the bug this split exists to kill."*
- Desk `229a04c` (`organizer-web/domain.js` → `mapReport`): `const wireStatus = dto.status` — the
  **workflow** field — and `dto.state` is never read anywhere in the desk. So a row whose lifecycle
  is `escalated` arrives as `status: "new"` and renders with the "New" pill.
- Measured in run 3, on the captured wire: server rows
  `[{state:"active",status:"new",yes:2,threshold:3},{state:"escalated",status:"new",yes:3,threshold:3}]`
  and `counts.escalated=1`; the desk renders two `New` cards and its summary strip reads
  **0 Escalated** (`artifacts/e2e/<stamp>/03-report-list.png`). The desk's own `escalated` status,
  `Escalated` label and `TRANSITIONS.escalated` row are therefore unreachable from the wire, and an
  *expired* report would render as `New` too (`workflowStatusOf` returns `new` unless resolved).
- `UI-2b` was **strengthened** for this (it previously accepted "any cue is enough", such as the
  votes-pill tone): it now requires each rendered row to agree with the wire `state` and the desk's
  "Escalated" counter to equal `counts.escalated`. Nothing was relaxed to keep a green tick; the
  count went from 31/31 (the shape the backend author measured, which cannot see this) to 30/31.
- Owner: ORG-WEB-DESK. Fixed at `2c193d9`: `mapReport` reads `dto.state ?? dto.status`, `expired` became its
  own terminal desk state, and the Escalated metric is taken from `counts.escalated` (carried on the page
  non-enumerably) instead of a local tally. Verified here: `UI-2b` passes with the escalated card rendering
  "Escalated", the strip reading `1 Escalated` against `counts.escalated: 1`, and no card claiming a state it
  is not in; `05-report-resolved.png` still shows the resolved flow unaffected.

### F-1 (CLOSED at doc `f33cfe4`) — the enroll preimage: how the harness behaves when the doc and the server disagree

At doc `ff6ffd9` the pinned contract said `"linkup-device-enroll-v1" ‖ pubkey(32)` (55 B, no `ts`)
while the server wanted `"linkup-org-enroll-v1" ‖ ts(uint32 BE) ‖ pubkey(32)` (56 B). The rehearsal
printed both layouts with the doc's path and commit and kept seeding through the server's shape,
recorded as a fallback. The spec worker repinned §5.0 to the 56-byte form at `f33cfe4` (naming
`enrollSignedBytes` itself) and `SEED-1` turned green with **no code change** — which is the point
of comparing instead of asserting a constant.

Residual risk worth naming: the harness reads the doc from a local worktree because the spec branch
is unmerged. It prints that path and commit every run and never fetches, so a stale copy shows up as
a disagreement, not as a false pass.

### F-2 (CLOSED at `348b546`) — the documented bearer was not implemented

Pinned contract: `201 {"enrolled":true,"install_pubkey":…}` and from then on `Authorization: Bearer
<install_pubkey>` on every `/device/v1` call, no minted token. At `049339c` the documented preimage
was accepted but the pubkey bearer got `401` and a `201` minted an opaque token. At `348b546` the
same assertions report `documented preimage accepted (56 B), install pubkey works as the bearer, no
token minted`, and `SEED-3` shows `bearer = install-pubkey (documented)` with no fallback in use.

### F-3 (CLOSED at `229a04c`, 2b43ae7) — the desk had no path to a RESOLVE frame

`TRANSITIONS` only offered `resolved` from the desk's own `ack` state while `WIRE_TO_DESK` mapped
`escalated → new`, so an active or escalated report offered `[ack, dismissed]` only and the platform
could not emit a RESOLVE frame from the UI at all. At `229a04c` every non-terminal state offers
`[resolved, dismissed]`; `WIRE-1`/`WIRE-2`/`WIRE-3` now verify a frame that the desk's own button
produced (`emitted=true`), and `UI-6` shows the desk rendering the result after a poll.

### F-4 (CLOSED at `229a04c`) — the desk PATCHed a status the server refuses

Acknowledge used to send `PATCH {"status":"ack"}`, which the server answers `400 invalid_status`;
because `ack` was the only door into the desk's `ack` state, F-3 could never be unlocked. `UI-5` is
now the regression test: it clicks the desk's own Resolve, requires the PATCH body to equal the
action the button advertised, requires `200`, and **scans every PATCH in the run for `"status":
"ack"`**.

## 6. Reading the JSON when a step fails

```bash
jq '.summary' artifacts/e2e/<stamp>/rehearsal-report.json
jq '.assertions[] | select(.status != "PASS")' artifacts/e2e/<stamp>/rehearsal-report.json
jq '.findings' artifacts/e2e/<stamp>/rehearsal-report.json
```

- `sources.server` / `sources.desk` — the exact commit each half came from. A finding is only
  meaningful with both SHAs attached. `sources.spec_doc` lists every copy of the pinned contract that
  was read, with its commit and a `dirty` flag.
- `enroll_layouts` — the two layouts side by side (doc vs server) for the run, and
  `enroll_doc_sources[]` — per doc copy, whether it agreed and why not. That pair is the whole
  argument of `SEED-1`, so it is in the JSON, not only in the console.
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

## 7. CI: deliberately workstation-only, and why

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
run against the single checkout — that exact mode is verified (§2.2), so the step below is
copy-pasteable rather than aspirational:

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
