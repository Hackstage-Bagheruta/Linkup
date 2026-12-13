# Organizer desk — live QA (read-only pass)

> Related: [`ANNOUNCE-COMPOSE-QA.md`](ANNOUNCE-COMPOSE-QA.md) walks the desk's *compose → publish →
> history → device read-back* flow against a locally booted copy of the same service, and names the
> one check to look at on the live desk that this read-only pass could not make (the signed
> announcement TTL vs the expiry the composer shows).

Task: `51f66fdd` DESK-QA-LIVE. Black-box run against the **live** deployment, driving the real HTTP
surface with a real session. Nothing was written to the service, nothing was deployed, nothing merged.

- **Host:** <https://linkup.zuik.us.to> (CT120 desk behind a CT100 reverse proxy, Cloudflare in front)
- **Run:** `2026-12-13T04:17Z`–`04:21Z`
- **Branch:** `qa/desk-live` · **base commit** `24d743e70cbd6b169b16adeee4c00d791e323c97` — this is also
  the commit whose `organizer-web/` matches the bundle actually served (§3).
- **Scope:** reads only. The **only** POST made was `POST /org/v1/session` (two demo logins). No `PATCH`,
  no `POST /org/v1/announcements`, no `DELETE /org/v1/session`, no deploy, no removal work.

All requests used a browser User-Agent. This is not cosmetic: a plain `python3 urllib` client from this
host is refused by the edge, while `curl` with a browser UA is served.

```
$ python3 -c "import urllib.request; urllib.request.urlopen('https://linkup.zuik.us.to/org/v1/reports')"
HTTPError 403 b'error code: 1010\n'
```

```bash
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
```

## 1. Verdict per panel

| # | Panel | Endpoint driven | HTTP | Verdict |
|---|-------|-----------------|------|---------|
| — | Staff sign-in | `POST /org/v1/session` | 200 | **PASS** (both demo accounts) |
| 01 | Live reports | `GET /org/v1/reports` | 200 | **PASS** — 19 rows, counts agree with rendering |
| 02 | Venue map | `GET /org/v1/venues` + `GET /fixtures/map/nibiru.geojson` | 200 / 200 | **PASS** — 19/19 reports geolocated (bundled venue geometry) |
| 03 | Crowd heat | `GET /org/v1/heat` | **503** | **FAIL** — `heatmap_unavailable`, no data; desk degrades correctly |
| 04 | Announcement (published list) | `GET /org/v1/announcements` | 200 | **PASS on transport/frames**, defect on readable text (§4.4) |
| 05 | Venue and POI status | `GET /org/v1/venues` | 200 | **PASS** — 32 POIs, all `open` |
| — | Auth negative control | `GET /org/v1/reports` (no token) | 401 | **PASS** |

Panel 03 is the only panel with a hard fail, and it is an **upstream outage, not a desk bug**: the desk
itself answers, stays "live", and states the heat uplink is down.

## 2. Session

```bash
curl -sS -A "$UA" -X POST 'https://linkup.zuik.us.to/org/v1/session' \
  -H 'Content-Type: application/json' -H 'Accept: application/json' \
  -d '{"user":"mara.desk","pass":"<desk-password>"}' -D - -o login-mara.json -w 'HTTP %{http_code}\n'
```

`HTTP 200`, `content-type: application/json; charset=utf-8`, `cache-control: no-store`, no `Set-Cookie`
(the token is a bearer token, carried in memory only — matches `api.js` `Authorization: Bearer <token>`).

Observed body shape (`token` elided):

```json
{"token":"<64 hex chars>","expires_at":1797178663,"expires_ts":1797178663,
 "username":"mara.desk","role":"organizer","key_id":1}
```

`expires_ts - login_ts = 43200 s` → 12 h session TTL. The client requires `{token, role, expires_ts}`
(`api.js:135`); all three are present, so login cannot fail on shape.

| Account | HTTP | role | key_id |
|---------|------|------|--------|
| `mara.desk` | 200 | `organizer` | 1 |
| `andrei.desk` | 200 | `organizer` | 1 |

Both demo accounts authenticate. Neither is a read-only/`lead` role, so role-restricted behaviour could
not be exercised (§6).

Auth negative control — the desk must not leak data before sign-in:

```bash
curl -sS -A "$UA" 'https://linkup.zuik.us.to/org/v1/reports' -w '\nHTTP %{http_code}\n'
# {"error":"unauthorized"}
# HTTP 401
```

## 3. Served asset versions

`GET /` → `HTTP 200`, 15601 B, `<title>LinkUp - organizer desk</title>`. One build stamp is used on every
asset; the module graph is self-consistent (no stamp skew, which would poison the browser cache on the
next deploy):

| Asset | Stamped reference | HTTP | Bytes |
|-------|-------------------|------|-------|
| `index.html` | (root, `/`) | 200 | 15601 |
| `styles.css` | `styles.css?v=15944a9` | 200 | 23819 |
| `app.js` | `app.js?v=15944a9` | 200 | 38925 |
| `domain.js` | `domain.js?v=15944a9` (imported by `app.js`) | 200 | 47523 |
| `api.js` | `api.js?v=15944a9` (imported by `app.js`) | 200 | 10986 |
| `poll.js` | `poll.js?v=15944a9` (imported by `app.js`) | 200 | 3649 |

The stamp is advisory only — `?v=0` still serves identical bytes (`cmp` clean for `app.js`, `domain.js`,
`styles.css`). `GET /nope.js` → `404`, so a missing asset fails loudly instead of silently serving HTML.

**Deploy parity.** Served `api.js`, `domain.js`, `poll.js`, `styles.css` are **byte-identical** to
`organizer-web/` at `24d743e`; served `app.js` differs only by the three `?v=15944a9` import stamps
(30 B) and served `index.html` only by the two asset stamps plus Cloudflare's injected challenge
`<script>` — i.e. **the deployment has no hand edits**. The desk's own suite passes on that code:

```
$ node --test organizer-web/*.test.js
# tests 78   # pass 78   # fail 0
```

**Drift:** `origin/main` has since moved to `d6725ae` (2 desk commits: `659e894` *ORG-E2E-DEVICE: …
stop calling missing heat an outage*, `6327f6f` rebase). Served `api.js` (10986 B) and `domain.js`
(47523 B) are **older** than main (12031 B / 48945 B). Not deployed yet — see §5 D2.

## 4. Panels

A session token `$TOK` from §2 is used throughout.

### 4.1 — 01 Live reports: PASS

```bash
curl -sS -A "$UA" -H "Authorization: Bearer $TOK" \
  'https://linkup.zuik.us.to/org/v1/reports' -w '\nHTTP %{http_code}\n'
```

`HTTP 200` (0.06 s). Body is an object, not a bare array:

```
{generated_at, categories[10], counts{…}, reports[19]}
```

- `counts`: `{"total":19,"active":5,"escalated":0,"resolved":3,"expired":11,`
  `"workflow":{"new":16,"ack":0,"resolved":3,"dismissed":0}}` — the lifecycle buckets sum to the total
  (5+0+3+11 = 19).
- `categories`: 10 entries, `{"code":0,"id":"overcrowding","threshold":10,"ttl_sec":1800}` … `code` 0–9,
  so every LOW-6 category exists.
- Row shape: `report_id, category, lat, lon, created_at, expires_at, yes, no, status, state, id,
  category_name, threshold, ttl_sec, votes_to_threshold, age_sec, expires_in_sec, resolved,
  resolution_status, resolved_at, resolved_by, resolution_frame_hex`. `lat`/`lon` are **strings**
  (`"43.964269"`), `state` is the LOW-6 lifecycle, `status` the workflow.
- `generated_at` was 121 s old at read time — the feed is being refreshed, not frozen.

Cross-checked the desk's own mapping (`mapReports`) against this exact payload: 19 rows →
`{new:5, expired:11, resolved:3}`, which is precisely `counts.active/expired/resolved`. All 19 rows carry
a usable location. **Every panel-01 cell the operator sees is backed by this response.**

### 4.2 — 02 Venue map: PASS (bundled geometry)

```bash
curl -sS -A "$UA" -H "Authorization: Bearer $TOK" 'https://linkup.zuik.us.to/org/v1/venues' -o venues.json
curl -sS -A "$UA" 'https://linkup.zuik.us.to/fixtures/map/nibiru.geojson' -w '\nHTTP %{http_code} bytes=%{size_download}\n'
```

- `/org/v1/venues` → 200, but the payload has **no GeoJSON `features`** (`{venue, zone_count, zones,
  pois}`), so `mapVenues()` returns `features: []` and the map falls back to the bundled fixture.
- `GET /fixtures/map/nibiru.geojson` → **200, 54584 B** (the desk requests it as
  `../fixtures/map/nibiru.geojson`, which resolves to `/fixtures/…` from `/`). `heat_zones.json` → 200,
  18440 B.
- Pins come from report `lat`/`lon`: 19/19 reports geolocated, so no pin is silently dropped.
- The attribution is honest about the substitution — it reads *"Bundled venue fixture (no tile
  requests)"* rather than claiming server geometry (`app.js:722`). No tile requests are made.

### 4.3 — 03 Crowd heat: FAIL (upstream down)

```bash
for i in 1 2 3; do
  curl -sS -A "$UA" -H "Authorization: Bearer $TOK" \
    'https://linkup.zuik.us.to/org/v1/heat' -w '\nHTTP %{http_code}\n'
done
# {"error":"heatmap_unavailable","reason":"fetch failed"}
# HTTP 503
```

503 on all three attempts (0.049 s), so it is not a flake. `/health`, `/crowd`, `/heatmap` on the same
origin are `404 not found`, i.e. the heat service is not reachable through this origin as
`docs/ops/UPLINK-API.md` §4 describes.

Per the wording introduced on main (`api.js`, D2), `503 heatmap_unavailable` means *deployed and
unwell* (a heat URL is configured but the upstream fetch fails), as opposed to `heat_not_deployed`
(no heat service on this origin at all). So CT120's org stack **is** configured for heat and its upstream
call is failing — service down, wrong URL, or egress/DNS on CT120. Not separable from outside the host
(no access to CT120, and that is out of scope for this task).

Desk behaviour is correct: `heatError` is kept out of the connection badge, the panel still renders and
says the uplink is down, and no level is estimated. **The panel has no data, though** — if crowd heat is
meant to be on screen during the demo, this is the one blocker.

### 4.4 — 04 Announcement (published list): PASS on frames, defect on text

```bash
curl -sS -A "$UA" -H "Authorization: Bearer $TOK" \
  'https://linkup.zuik.us.to/org/v1/announcements' -w '\nHTTP %{http_code}\n'
```

`HTTP 200` → `{"announcements":[ … 2 rows … ]}`, row shape
`{id, kind, created_at, expires_ts, title, body, priority, audience{kind,zone_ids}, frame_hex,
signed_frame_b64}`: `2ade93b8bb642440`, `f67498c9b45283c9`, both `kind:"alert"`, `priority:0`,
`audience {kind:"all"}`, `frame_hex` 183 B / 174 B, plus `signed_frame_b64`.

Frames are well-formed: `inspectSignedFrame()` → `state:"structure_ok"`, `key_id:1` for both. The message
text really is inside the frame — decoding the hex yields *"Water point at the Nibiru main gate is out of
order - use the Garden Stage bar."* and *"Halo stage changeover in 10 minutes: expect crowding at the
east exit…"*.

The first row, captured verbatim on 2026-12-13T03:20:47Z (msg_id `2ade93b8bb642440`, `created_at`
1797132047, `ttl_sec` 1800, `src_id` `332fdabfc91856f6`, `payload_len` 81 ⇒ 38 + 81 + 64 = **183 B**):

```
0103000002002ade93b8bb6424406b1e0f0f0708332fdabfc91856f6ffffffffffffffff00510101576174657220706f696e74
```

That paste is **51 of the 183 bytes** — header plus 13 payload bytes, no signature — so it can never
verify, and it is kept as a negative fixture (`fixtures/org/desk_frame.debug.json#live_capture`) rather
than quoted as evidence of a signed frame. Note also `src_id 332fdabfc91856f6 ≠ 21fe31dfa154a261`
(`SHA-256` of the bundled demo key 1): the live desk signs with its own random
`ORG_SIGNING_SEED_HEX`, which is why no shipped build renders these rows. Trusting the desk, and the
exact operator steps to do it, is `docs/ops/ANNOUNCE-KEY-TRUST.md`.

Two defects, both visible to the operator (D3/D4):

- `title` and `body` are **`null`** in the DTO and the desk does not decode the frame text for the
  history list, so `mapAnnouncement()` renders both rows as *"alert announcement"* with an empty body.
  The written announcement is unreadable in the published list even though it is in `frame_hex`.
- The DTO carries **no `sig` and no `verify`**, and `signatureStateOf()` labels a `structure_ok` frame
  with no signature as `"signed"`. The badge is therefore structural, not cryptographic — it must not be
  read as "the server verified this signature".

Both are fixed by ANNOUNCE-DESK-TEXT (br `feat/announce-desk-text`): the announcements DTOs carry `text`
decoded out of the signed frame, `title`/`body` derived from exactly what was signed (plus `stage` for a
stage update), and `verify: {ok, key_id}` — a real Ed25519 check against the desk's own key. The frame
bytes are unchanged, so a phone sees the same wire artifact. On the desk side `mapAnnouncement()` and
`describeSendResult()` show `signed` only when the service reports `verify.ok`, and `Signature unverified`
with the server's reason when it reports a failure.

### 4.5 — 05 Venue and POI status: PASS

Same endpoint as 4.2 (`GET /org/v1/venues`, 200, 4901 B):

```
venue       "NIBIRU (Costinesti-Tuzla, Constanta)"
zone_count  32      zones[32]  {zone_id, id:"zone-N", name}
pois[32]    {id:"zone-N", zone_id, name:"Main Stage", lat:null, lon:null, status:"open"}
```

All 32 POIs are `open`, so the panel renders 32 rows and a truthful summary. Payload details the panel
does not use (D5): the venue display name and the 32-zone catalogue are dropped by `mapVenues()`, POI
`lat`/`lon` are `null`, and the POIs carry `zone_id` but no `kind`, so the "Kind" column shows `poi` for
all 32 rows.

### 4.6 — Adjacent route: `GET /org/v1/whoami` → 404

```bash
curl -sS -A "$UA" -H "Authorization: Bearer $TOK" 'https://linkup.zuik.us.to/org/v1/whoami'
# {"error":"not_found"}   HTTP 404
```

Not a defect in the desk — the shipped client never calls it. `docs/ops/ORGANIZER-QA.md` §2.3 expects it
(D7).

## 5. Defects and notes

| ID | Sev | Finding |
|----|-----|---------|
| D1 | **high (demo)** | `GET /org/v1/heat` → 503 `heatmap_unavailable` ×3; no crowd heat data. Upstream failure on CT120's side; the desk degrades correctly. |
| D2 | med | Deployed desk == `main@24d743e`; `origin/main` is 2 desk commits ahead (`659e894`, `6327f6f`) including the `heat_not_deployed`/`heatError` distinction. Redeploy would give clearer heat wording. |
| D3 | med | **fixed** on br `feat/announce-desk-text` (ANNOUNCE-DESK-TEXT): announcement history showed no text — DTO `title`/`body` were `null` and the text lived only in `frame_hex`, so rows read "alert announcement" (§4.4). |
| D4 | med | **fixed** on br `feat/announce-desk-text` (ANNOUNCE-DESK-TEXT): "Signed" was structure-only — the DTO now carries `verify: {ok, key_id}` from a real Ed25519 check and the desk refuses to show `signed` when the service reports a failure. |
| D5 | low | `/org/v1/venues` venue name + 32-zone catalogue are discarded by `mapVenues()`; every POI's "Kind" renders as `poi` (the DTO ships `zone_id`, no `kind`). |
| D6 | low | No GeoJSON in `/org/v1/venues`, so the map always draws the bundled fixture; attribution correctly says so. |
| D7 | low (docs) | `ORGANIZER-QA.md` §2.3 expects `GET /org/v1/whoami` (404 live) and §3.1 a status filter of active/escalated/expired/resolved, but the shipped desk filters `new/escalated/expired/resolved/dismissed` client-side. Doc drift, not a code bug. |
| D8 | low | The 503 body leaks an internal detail to the authenticated client: `"reason":"fetch failed"`. |
| D9 | low (contract) | Server-side `/reports` query semantics are a footgun: `?status=all` returns **0** rows (not a sentinel), `?status=` accepts workflow words (`new`→16, `ack`→0, `resolved`→3), and `category`/`zone` are accepted but **ignored** (each returned all 19). **No user impact today** — the desk sends no query at all (see §5.1) and filters in the browser. **FIXED** on branch `qa/reports-visibility`: `all` is "no filter", `?category=`/`?zone=`/`?since=` filter for real, impossible values are 400 — see `docs/ops/REPORTS-VISIBILITY-QA.md` §2 (Q1–Q3). |

### 5.1 Why D9 does not break panel 01

`fetchDeskSnapshot()` calls `api.reports()` with defaults `{status:"all",category:"all",zone:"all",
since:null}`, and `buildQuery()` (`domain.js:1027`) drops `null`/`""`/`"all"`. The desk therefore issues
a bare `GET /org/v1/reports` — exactly the request recorded in §4.1, which returns all 19 rows. Status,
category and zone filtering happen in `visibleReports()` **client-side** over `state`-derived statuses.
Do not "fix" panel 01 by pushing the UI filter to the server: that would return empty lists.

## 6. Not verified

- **No browser.** Everything above is HTTP + the desk's own modules run in `node` against the captured
  payloads. DOM state, CSS layout, keyboard/a11y behaviour and the visual map were **not** rendered.
- **Write paths were not exercised** (read-only scope): `PATCH /org/v1/reports/{id}`,
  `PATCH /org/v1/pois/{id}`, `POST /org/v1/announcements`, `DELETE /org/v1/session` (so revocation on
  sign-out is unproven). The announcement **send** path is therefore completely unverified.
- **Role behaviour**: both demo accounts are `organizer`/`key_id 1`; no `lead` or read-only role was
  available, so role-gated UI/403 behaviour is unproven.
- **Heat with data**: panel 03 could not be seen in its success state.
- **Root cause of D1** cannot be localised from this host (no CT120 access; deploy/removal forbidden).
- Session **expiry** handling (`401` mid-session → re-login prompt) was not waited out.

## 7. Reproduce

```bash
export TMPDIR=$HOME/.cache/tmp            # /tmp is full on this host
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
H=https://linkup.zuik.us.to

curl -sS -A "$UA" "$H/" -o desk.html -w 'desk HTTP %{http_code} bytes=%{size_download}\n'
for f in app.js api.js domain.js poll.js styles.css; do
  curl -sS -A "$UA" "$H/$f?v=15944a9" -o "d-$f" -w "$f HTTP %{http_code} bytes=%{size_download}\n"
done

TOK=$(curl -sS -A "$UA" -X POST "$H/org/v1/session" -H 'Content-Type: application/json' \
  -d '{"user":"mara.desk","pass":"<desk-password>"}' | python3 -c 'import json,sys;print(json.load(sys.stdin)["token"])')

for p in reports heat venues announcements; do
  curl -sS -A "$UA" -H "Authorization: Bearer $TOK" "$H/org/v1/$p" -o "p-$p.json" \
    -w "$p HTTP %{http_code} bytes=%{size_download}\n"
done
curl -sS -A "$UA" "$H/org/v1/reports" -w '\nunauth HTTP %{http_code}\n'   # expect 401
```
