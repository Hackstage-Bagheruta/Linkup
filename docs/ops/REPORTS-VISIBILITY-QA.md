# Reports visibility — can an organizer SEE reports today?

Task: REPORTS-VISIBILITY (branch `qa/reports-visibility`). Question asked, answered with commands:
**can an organizer see reports — counts, list, every filter, and are a report's fields arriving
intact?** Local proof drives the real service + real signed device frames + the desk's own client
modules; the live pass is read-only against the deployed desk.

## 1. Verdict, one screen

**Code: YES — an organizer can see reports, and after this branch what they see is right.**
**Live desk, right now: NO — and the blocker is not the reports path.**

| | Live deployment (`linkup.zuik.us.to`) | This branch (local, real service + real browser) |
|---|---|---|
| Sign in | **BROKEN at 04:53Z** — `401 unauthorized` for both demo accounts, and for a token that was valid 2 min earlier (`POST /session` with `{user,pass}`, `{username,password}` and the RULED `{secret}` all 401; `{}` still answers `400 invalid_credentials_body`, so the endpoint itself is the current build). `/org/v1/health` is `200` with `reports: 19`, so the service and its data are up — the credentials are what changed | `POST /org/v1/users` 204 → `POST /org/v1/session` 200 → `role: organizer`, token accepted on every desk GET |
| Reports come back | 200, `19` rows, `categories[10]`, `counts {total 19, active 3, escalated 0, resolved 3, expired 13, workflow {new 16, ack 0, resolved 3, dismissed 0}}` | 4 rows: escalated / dismissed / resolved / expired, each reached through the normal path |
| List renders | yes — 19 rows map 1:1 through `mapReports`, order is votes-then-age | yes — 4/4 rows survive the mapping; a real Chromium screenshot shows `Fire or smoke · 3 yes / 0 no · Escalated` and `Medical emergency nearby · 2 yes / 0 no · New`, strip `2 Open / 1 Escalated / 1 At threshold` |
| Status filter | works (client-side: 3 new / 3 resolved / 13 expired / 0 escalated) | works for all five: new, escalated, resolved, dismissed, expired |
| Category filter | works (client-side) | works, and now server-side too (`?category=` used to be ignored) |
| **Zone filter** | **DEAD** — 19/19 rows render "No zone"; picking any zone shows **0 rows** | **FIXED** — zone 0 → "Zone 0 - Main Stage", zone 1 → "Zone 1 - Garden Stage", a fix outside every polygon stays "No zone" |
| Fields dropped | **`zone_id` missing on 19/19 rows** (the one field the zone column and zone filter need) | 23/23 DTO fields present; every field the panel renders has a producer |
| Server query sentinels | `?status=all` → **0 rows**, `?state=all` → **0 rows**, `?category=4` → 19 (ignored), `?zone=0` → 19 (ignored), `?since=<now>` → 19 (ignored) | `all` = no filter; `?category=`/`?zone=`/`?since=` actually filter; impossible values are `400` |
| Crowd heat | **503 `heatmap_unavailable`** — `/health` says `heat.lastError: "fetch failed"`. Upstream, not the desk | 503 on the stubbed-down uplink (expected in the harness) |

**What exactly still blocks an organizer today:** (1) the live desk password/session state — an ops
change on CT118/CT120, read-only for this task, nobody can sign in until the current credentials are
known; (2) the deployed build still predates this branch, so the zone column/filter is dead on the
live desk until it is deployed; (3) crowd heat is a 503 because the heat uplink on CT120 cannot reach
its service — **the heat panel has no data and that is not a desk bug.**

## 2. What was reproduced, then fixed (one test each)

Local harness: `node server/org/reports-visibility.e2e.mjs` — boots `createOrgServer()`, enrols four
real Ed25519 installs, posts real signed LOW-6 REPORT/VOTE frames through `POST /device/v1/frames`,
dismisses/resolves through the desk contract, then drives the desk's **own** modules
(`organizer-web/api.js` → `fetchDeskSnapshot`, `domain.js` → `mapReports`/`visibleReports`/
`reportCounts`). Before the fixes it was **24/37**; now **37/37**.

| # | Defect (evidence) | Fix | Test |
|---|---|---|---|
| Z1 | Desk zone column and zone filter were dead: the wire never carried `zone_id`, so 19/19 live rows said "No zone" and `zone=<n>` matched 0 rows. The desk code was already correct and starved | `deskReportDto()` now carries `zone_id`, computed by `zoneForFix()` from the row's **stored** 1e-6 fix with the project's one geometry function (`core/heatmap pointInPolygon`, the heat path's own), ascending zone id, `null` outside every polygon | `server/org/server.test.mjs` §"zone_id: the zone the stored fix falls in, and null outside every polygon" |
| Z2 | `Number(null) === 0`: a report outside every zone rendered **"Zone 0 - Main Stage"** and matched the zone-0 filter. Latent only because `zone_id` was always absent before Z1 | `mapReport()` treats `null`/`undefined`/`""` as "no zone" instead of coercing to 0 (the same trap `parseCoarseLatLon()` already documents) | `organizer-web/domain.test.js` §"zone_id: null stays \"No zone\" and is never read as zone 0" |
| Q1 | `?status=all` and `?state=all` returned **0 rows** — the desk client's own "no filter" sentinel blanked the desk with a 200 | `all`/``/absent mean "no filter" on every desk filter | `server.test.mjs` §"?status=all / ?state=all mean \"no filter\", not \"nothing\"" |
| Q2 | `?category=` was accepted and **ignored** (19 rows for every value): an ignored filter shows data the operator asked to hide | implemented, `400 invalid_category` outside 0..9 | `server.test.mjs` §"?category= filters the LOW-6 code…" |
| Q3 | `?zone=` and `?since=` (both in the frozen contract, contract row 3) were accepted and ignored | implemented on the stored fix / `created_at`, `400 invalid_zone` / `400 invalid_since` | `server.test.mjs` §"?zone= filters by the zone the fix is in…" and §"?since= filters on created_at" |
| Q4 | `counts` had no lifecycle bucket for a desk-only closure: `active+escalated+resolved+expired` stopped summing to `total` the first time an organizer dismissed a report | added `counts.dismissed` (the word `reportState()` already returns) | `server.test.mjs` §"counts: a dismissed report is counted, so the lifecycle buckets sum to total" |
| Q5 | `age_sec: null` became `0` → a two-hour-old report rendered "just now" | fall back to the age derived from `created_at` | `domain.test.js` §"age_sec:null falls back to the age derived from created_at" |

Non-vacuous: with the three source files reverted, the new tests fail (**7** server + **2** desk) and
the harness goes back to 24/37; with them, everything is green.

## 3. Do the live reports even HAVE zones?

Zone attribution on the live 19 rows (fixture polygons, `pointInPolygon`): **5 of 19 fixes fall inside
a zone** (zone 0 ×2, zone 3, zone 10, zone 19) and **14 are outside every polygon**. So after deploy,
5 rows gain a real zone label and the other 14 keep saying "No zone" — correct, not a regression: the
catalogue covers part of the venue bbox and the desk must not invent a zone (`zoneForFix` never does).

## 4. Crowd heat — plainly

`GET /org/v1/heat` is **503 `heatmap_unavailable`** on the live desk; `/org/v1/health` reports
`heat.baseUrl: http://127.0.0.1:8787`, `heat.lastError: "fetch failed"`. The desk degrades correctly
(no levels invented, panel states the uplink is down) but **the heat panel has no data today**. That is
an upstream/service reachability problem on CT120 — not fixed here, not fixable from this host.

## 5. Verified / not verified

Ran (real output in §1–2):

```
node --test organizer-web/*.test.js                                  # tests 83  pass 83  fail 0
node --test server/org/server.test.mjs                               # tests 42  pass 42  fail 0
node --test server/org/conformance.test.mjs                          # tests 62  pass 62  fail 0
node --test core/vectors.test.mjs                                    # tests 6   pass 6   fail 0
node server/org/reports-visibility.e2e.mjs                           # checks 37 pass 37 fail 0
node tools/e2e/platform_rehearsal.mjs --org=<this worktree> --web=<this worktree>
                                                                     # VERDICT: 31/31, exit 0
```

The rehearsal needs `--org`/`--web`: with no arguments it silently rehearses
`~/.cache/wt-orgqa-verify2` + `~/.cache/wt-web-desk` (two stale checkouts), which is why its
`UI-2b/UI-4/UI-5/SEED-2` findings are reproducible on `origin/main` too — they are **not** caused by
this branch and do not reproduce against this worktree.

Not verified (needs hardware/host access, unchanged by this branch):

- **Real phone → desk**: no Android/iOS device here; the frames are byte-identical to the ones the
  apps build (`core/reports buildReportFrame`), but the BLE hop and the phone UI are device-only.
- **Live desk after deploy**: this branch is not deployed (and must not be by me), so the zone column
  and the query fixes are proven locally only.
- **Live sign-in**: blocked at 04:53Z (§1) — the current desk credentials are an ops fact on CT118/CT120.
- **Heat with data**: could not be seen in its success state anywhere.

## 6. Reproduce

```bash
export TMPDIR=$HOME/.cache/tmp
cd <worktree of qa/reports-visibility>

node server/org/reports-visibility.e2e.mjs        # local, real service + real desk modules, exit 1 on any invisible report
node --test server/org/server.test.mjs            # per-defect regressions
node --test organizer-web/*.test.js               # desk mapping regressions
node tools/e2e/platform_rehearsal.mjs --org=$PWD --web=$PWD   # real Chromium against this branch

# live, read-only, browser UA (plain urllib gets Cloudflare 1010)
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
H=https://linkup.zuik.us.to
curl -sS -A "$UA" "$H/org/v1/health"
curl -sS -A "$UA" -X POST "$H/org/v1/session" -H 'Content-Type: application/json' \
  -d '{"user":"<desk user>","pass":"<current desk password>"}'
TOK=<token>; curl -sS -A "$UA" -H "Authorization: Bearer $TOK" "$H/org/v1/reports"
```
