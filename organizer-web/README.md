# LinkUp organizer desk

The real organizer desk for LinkUp: a no-build-step browser front-end for the `/org/v1`
staff API. It replaces the earlier static prototype (and its fictional `mock-service.js`) with
a live client that signs in, polls the API every 5 s, and lets an organizer act on what the
phones report.

The directory used to hold a static prototype with fictional sample data and a mock
announcement gateway; the desk above replaces it. What that prototype got wrong stays
documented here so the difference is not lost.

> ## History: the prototype this desk replaced
>
> This directory is a **static UI prototype** with fictional sample data and a mock announcement gateway.
> The organizer platform contract is [`docs/ops/ORGANIZER-PLATFORM.md`](../docs/ops/ORGANIZER-PLATFORM.md) **v1**
> (task `ca41bd00`): desk API `/org/v1/*`, device API `/device/v1/*`, reports per
> [`docs/spec/LOW-6.md`](../docs/spec/LOW-6.md), announcements per `docs/SPEC.md` §5.3/§5.4, heat per
> [`docs/ops/UPLINK-API.md`](../docs/ops/UPLINK-API.md) v1.1.
>
> - `mock-service.js` and `createMockGateway()` are **mock only**: they are replaced by the `/org/v1` client
>   (task `f27a7b4e` ORG-WEB). Nothing here talks to a server, and nothing here is what gets deployed.
> - The prototype's own report model (free-text `summary`, `area`, `Severity`, local `open/resolved` flags) is
>   **not** the wire model. Real reports are LOW-6 REPORT frames: 10 fixed categories (codes `0..9`), the
>   reporter's own GPS fix, `created_at` and an anonymous key — **no free text, no photo, no severity**
>   (LOW-6 §5, ORGANIZER-PLATFORM §8.4).
> - Deployed desk screens and their API bindings are listed in ORGANIZER-PLATFORM §10; the deployment story is
>   [`docs/ops/DEPLOY.md`](../docs/ops/DEPLOY.md) + `deploy/uplink/RUNBOOK.md`.

> A local, browser-only organizer dashboard for aggregate crowd and safety reports. It includes a list and a map rendered from the repository's offline `fixtures/map/nibiru.geojson`; it does not fetch map tiles or contact a service. Report state is saved to this browser's local storage. Announcement preview uses a mock gateway and never sends to attendees.

The contract it speaks is CONTRACT v0, frozen as v1 in
`docs/ops/ORGANIZER-PLATFORM.md` (task `ca41bd00`, branch `docs/organizer-platform-spec`).
This directory implements the desk side only; the server lives in `server/org/` (task
`d2fa3447`) and the phone halves live in the Android and iOS apps.

## What is here

| File | Role |
|---|---|
| `index.html` | Session screen plus the desk shell. Everything is plain HTML, no framework. |
| `styles.css` | The existing dark field-ops look, with no upper-cased text anywhere. |
| `domain.js` | All pure logic: DTO mapping, status transitions, announcement payload and audience building, heat staleness, POI mapping, map projection, polling backoff, connection state, error mapping. |
| `api.js` | The `/org/v1` client: `fetch`, bearer session in memory, one snapshot helper for a full poll cycle. |
| `poll.js` | The 5 s refresh loop with exponential backoff (5 s → 10 s → 20 s → 40 s → 60 s cap, ±25 % jitter), no overlapping cycles, stops itself on a 401. |
| `app.js` | DOM wiring only: rendering, forms, keyboard handlers. |
| `*.test.js` | `node --test` suites (no dependencies, no browser). |

## Screens

- **Session** - `POST /org/v1/session` with user and password; the token is kept in memory and
  optionally in `sessionStorage` for one tab (checkbox on the form, off by default). The role
  chip shows what the server returned. Signing out calls `DELETE /org/v1/session` and drops the
  token locally even if the revocation request fails.
- **Live reports** - LOW-6 §3 integer categories (`0..9`, never a bucket of our own, an
  out-of-range code renders as `Unknown (<n>)`), yes/no votes, ordered by votes then age; there
  is no severity on the wire and none in the model. Filters by status, category code, zone and
  free text; a detail panel with the actions the current status allows, written with
  `PATCH /org/v1/reports/{id}`. The organizer service accepts exactly `{status: "resolved"}` and
  `{status: "dismissed"}` (server/org/server.mjs, frozen spellings), so those are the only two
  actions the desk has and they are offered from every non-terminal state - `new` and
  `escalated` alike. There is no Acknowledge button: the desk used to invent a local `ack`
  status, the server answered `{status:"ack"}` with `400 invalid_status`, and because Resolve was
  gated behind that ack nobody could resolve anything from the desk (caught by the platform
  rehearsal, `test/platform-e2e`). Terminal states (`resolved`, `dismissed`) offer nothing
  because the service has no un-resolve. `domain.test.mjs` asserts that every status the desk
  can emit is inside the server's accepted set, so a future action cannot bring the 400 back.
- **Venue map** - the venue geometry from `GET /org/v1/venues`, with coarse report pins for
  reports that carry the reporter's opt-in `coarse_latlon`. No tiles, no precise coordinates.
- **Crowd heat** - `GET /org/v1/heat` rendered exactly as published (`0..4` CrowdScale, `0x0F`
  shown as "No data"), with the snapshot age, its TTL and the signed frame size. Nothing is
  interpolated or estimated by the browser.
- **Announcement** - title (80 bytes), body (500 bytes), priority, audience everyone-or-zones
  with a zone picker, preview before sending. `POST /org/v1/announcements` returns the signed
  broadcast frame and `GET /org/v1/announcements` is the published history; the list shows the
  server's copy of every announcement, merged with anything this tab sent, with the signature
  state and the frame structure checks from `docs/SPEC.md` §5.1. The signature itself is not
  re-verified in the browser because the org public key lives server-side - the UI says so
  instead of implying more, and shows "the server verified the frame" only when the response
  carried `verify.ok`.
- **Venue and POI status** - `PATCH /org/v1/pois/{id}` with `open|busy|closed|moved`.

## Run it locally

Serve the repository root (the desk reads `../fixtures/map/*.json` for zone names and the
fallback venue geometry) and make `/org/v1` reachable on the same origin:

```sh
python3 -m http.server 4173        # static files only; the API needs the org backend
```

Open <http://localhost:4173/organizer-web/>. In production nginx serves the desk and proxies
`/org/v1` on the same origin, which is why the client defaults to its own origin. For a
different API host during development, append `?api=https://host[:port]` (only `http(s)` URLs
are accepted; anything else is ignored and reported on the sign-in screen). A cross-origin API
must answer CORS preflights - same-origin deployment avoids that entirely.

There is no build, no bundler, no CDN and no `npm install`: the browser loads the ES modules
directly and Node runs the same files under test.

## Tests

```sh
node --test organizer-web/*.test.js
```

- `domain.test.js` - DTO mapping and enum degradation, coarse-location shapes, status
  transitions (including the impossible ones), announcement limits and zone audiences, signed
  frame structure, sent-list signature states, heat mapping and staleness, POI mapping,
  backoff, connection states, HTTP error mapping, map projection.
- `api.test.js` - the real client against a fake `fetch`: credentials only ever reach
  `/session`, the token never rides in a URL, 401 clears the session and stops the desk, error
  codes map to terminal or retryable messages, transitions are validated before the request,
  sign-out revokes, and no mock data layer remains.
- `poll.test.js` - fake clock: 5 s cadence, exponential backoff and recovery, no overlapping
  cycles, 401 stops the loop, manual retry, hidden-tab stop/start.
- `labels.test.js` - the accessibility guard: no `text-transform: uppercase` and no all-caps
  text nodes, every control labelled, keyboard reachable, live regions for async status, no
  inline handlers, no remote script/style/CSS framework references, and useful copy when the
  network is down.
- `a11y.test.js` - the deeper accessibility pass (task `3334f049`): WCAG contrast maths over the
  design tokens at the sizes they are used (`--faint` had to move from `#687068` to `#8d948d` to
  clear 4.5:1), a source-level audit of the shipped markup and of every template string in
  `app.js` (labels, live regions, roles, table headers, skip link, `aria-current`), a
  focus-indicator coverage check, `prefers-reduced-motion`, one and only one polite live region,
  and a **negative-control test** that deletes each guard in turn and asserts the audit then
  fails, so the audit cannot silently become vacuous. It also locks the LOW-6 category labels
  and the frozen routes so an accessibility change cannot drift the data contract.

## Accessibility

This is a keyboard-first desk: staff operate it during an event, sometimes one-handed, often in
glare, and a status change that is not announced is a status change that did not happen.

- **Keyboard only.** Everything works with Tab, Enter, Space, the arrow keys and Escape: sign
  in, filter the list, open a report, acknowledge/resolve/dismiss/reopen it, post an
  announcement, change a POI status. No flow needs a pointer.
- **Skip link.** The first Tab on the desk reveals `Skip to the report list`, which moves focus
  (not just scroll) to `#report-list`, because the list is the working surface. The map is
  `aria-hidden` decoration; the list is the accessible equivalent and says so.
- **Visible focus everywhere.** One `:focus-visible` rule gives every focusable thing a 3px
  ring with a 2px offset; green controls get a white ring so it never disappears against the
  brand colour. `outline: none` is never used without a replacement.
- **Roles, not clickable divs.** Report cards, map/filter controls, actions and the POI editor
  are real `<button>`, `<select>`, `<input>` and `<table>` elements with `<caption>` and
  `<th scope="col">`. The heat grid and the sent-announcement list are real `<ul>`/`<li>` lists.
- **Live regions.** One polite region (`#desk-toast`) announces confirmations - a resolve says
  "Report marked Resolved. The next poll confirms it with the server." - and `#feed-status`
  announces new reports on a poll without re-announcing the whole list. The feed carries
  `aria-busy` while a request is in flight so a screen reader is not flooded mid-update. Poll
  updates are diffed by signature, so a 5 s cadence does not turn into a 5 s monologue.
- **No dialog trap.** The report detail is a labelled `region`, not a modal: focus moves into it
  when it opens, its first Tab lands on the first action, and tabbing on leaves it. `Escape` and
  the `Close` button return focus to the card that opened it.
- **Labels, not placeholders.** Every field has a `<label for>`; placeholders are only examples.
  The active filter chips use `aria-current="true"` and can be removed with the keyboard.
- **Contrast.** Body text is `--text` on `--bg`; the muted token was raised to `#8d948d` so the
  11-12px metadata that actually ships clears AA. The focus ring clears 3:1.
- **Reduced motion.** `prefers-reduced-motion: reduce` neutralises every transition, animation
  and transform, including the skip link slide and the live dot pulse.
- **No uppercase.** No `text-transform: uppercase` and no all-caps text nodes anywhere; section
  eyebrows are mixed case by design.

### Proving it

The static tests above run in CI. The interactive behaviour is proved by two harnesses kept out
of the repo (they need a headless browser, which the repo does not depend on):

```sh
# axe-core 4.14.1 injected over 4 states (sign-in, desk, report detail, announcement preview)
DESK_URL=http://127.0.0.1:4288/organizer-web/index.html python3 axe-run.py out.json after

# keyboard-only walkthrough: fails if Tab order skips a control, if a focused control has
# no >=3px ring, if a resolve/announce is not announced, or if focus is trapped in the detail
DESK_URL=http://127.0.0.1:4288/organizer-web/index.html python3 kbd-walkthrough.py --label after
```

Both are run against a seeded stub of the frozen `/org/v1` contract. Results from the pass that
shipped this work: axe went from 3 rules / 78 violating nodes (color-contrast 71,
label-content-name-mismatch 4, nested-interactive 3) to **0 violations in 4 states**, and the
walkthrough covers 32 checks over 31 tab stops, all passing. Negative controls are in the report:
deleting the skip link, the toast's `aria-live` and the global focus ring fails 5 node tests and
the walkthrough; replacing a label with a placeholder makes axe report `label-title-only` again.

### What axe cannot see

Axe cannot know that a skip link is required, that a confirmation must be announced, or that a
poll must not re-announce the whole list. Those are covered by `a11y.test.js` and the keyboard
walkthrough, and the manual checklist in the task report covers what neither can: a real screen
reader (Orca) reading the feed, a 200% zoom pass, and Windows High Contrast Mode.

## Behaviour under failure

Every panel renders from the last good snapshot and says what it is missing; the header chip
and the banner carry the truth (live, stale, silent, offline) together with the last successful
sync time and the next retry delay. `Retry now` re-polls immediately, and a hidden tab stops
polling. Nothing is written to `localStorage`; the only optional persistence is the tab-scoped
`sessionStorage` token.

## Notes on the prototype this desk replaced

- There was no existing organizer web app, report service, or web-to-mesh gateway in this repository. The prototype was separate from attendee mobile screens and does not change the BLE protocol or attendee flows.
- Since no approved live report dataset exists, its map pins and report records were clearly identified as local fictional samples. Coordinates point to broad areas on the existing festival map; marker size indicated sample submissions and did not represent exact locations or people counts.
- The map is the licensed/local vector fixture already in the repository. Attribution shown in the UI is retained from its metadata: OpenStreetMap contributors. No raster satellite layer or external map request is used.
- The real integration is specified in [`docs/ops/ORGANIZER-PLATFORM.md`](../docs/ops/ORGANIZER-PLATFORM.md) v1, not here: `organizer-web/mock-service.js` is replaced by the `/org/v1` desk client and `createMockGateway()` in `organizer-web/domain.js` by that same service, which signs announcements and RESOLVE frames server-side with an organizer key (`key_id` 1..8, `docs/SPEC.md` §7.1/§7.2). The browser never holds a signing key and never sends an unsigned instruction. Do not send announcements directly from this browser prototype.
- Its `localStorage` was a convenience for the demo only; it was not a shared or durable organizer record.

## Frozen route set

The desk speaks exactly these routes and nothing else (task `f27a7b4e` route freeze):

```
POST   /org/v1/session              {user, pass}      -> {token, role, expires_ts}
DELETE /org/v1/session                                (revokes)
GET    /org/v1/reports              ?since&status&category&zone
PATCH  /org/v1/reports/{id}         {status}
GET    /org/v1/announcements        ?since
POST   /org/v1/announcements        {title, body, priority, audience, expires_ts}
GET    /org/v1/heat                                   -> {snapshot_at, ttl_sec, zones[], frame_hex}
GET    /org/v1/venues
PATCH  /org/v1/pois/{id}            {status}
```

`api.test.js` asserts this list by recording every call the client can make, and fails if any
unfrozen name (`/org/v1/login`, `/org/v1/logout`, `/org/v1/heatmap`, `/org/v1/health`,
`/org/v1/users`, or the old `{action}` body) appears in the browser modules.

## Contract notes

- `expires_ts` is sent in epoch **seconds** (the same unit as `created_ts`); the desk treats any
  timestamp value as seconds, milliseconds or ISO-8601 on the way in.
- `coarse_latlon` is accepted as `[lat, lon]`, `{lat, lon}` or `"lat,lon"` - CONTRACT v0 fixes
  the field name but not the encoding, so the mapper is deliberately tolerant and always
  rounds to 4 decimal places. A phone fix arrives as `lat`/`lon` at 6 decimals (LOW-6 §2) and is
  labelled as a reported fix, not as a coarse area; `null` coordinates mean "no location" and
  never become `0,0`.
- Categories are the LOW-6 §3 codes 0..9 with their exact labels; thresholds and TTLs are
  mirrored from `core/reports/report.mjs` so the desk can show "votes to threshold". An unknown
  or missing code is displayed as `Unknown (<n>)` / `Category not reported` - never coerced into
  a real category. `GET /org/v1/reports` carries TWO fields (§6.3): `state` is the LOW-6
  lifecycle (`active|escalated|resolved|expired`, read-only) and `status` is the organizer
  workflow (`new|resolved|dismissed`). The desk renders the lifecycle from `state`, falling
  back to `status` for an older server, and maps it to `new|escalated|resolved|expired`; a
  desk `dismissed` is the organizer's own closure, not an expired report. `escalated` and
  `expired` each keep their own filter option and tone, and `escalated` keeps its Resolve
  button instead of being flattened into `new`. The summary strip takes `counts.escalated`
  from the server so it cannot disagree with the rows, and the wire value is still shown
  verbatim in the detail panel when it says something the desk label does not.
- `GET /org/v1/venues` may answer with a GeoJSON `FeatureCollection` or a plain POI list. When
  some entries carry a `status`, only those are listed as points of interest and the rest is
  drawn as map background; when none do, every entry is listed so nothing disappears silently.
- Announcement frames are accepted as the frozen `frame_hex` (lowercase hex of the signed
  BCAST) and as `signed_frame_b64` from older builds; the desk checks the frame structure
  (`version`, `type 0x03`, broadcast `dst_id`, `payload_len`, total length, `key_id`, `kind`)
  and never claims to verify the Ed25519 signature it cannot see the key for.
- `frame_hex_invalid` (400) is surfaced as a frame fault, not a generic rejection: it means the
  server could not hand phones a verifiable frame. A 405 is shown together with the `Allow`
  header, so a route-name mismatch names the methods the server does accept.
- The announcement list is the server's history: `GET /org/v1/announcements` wins on id
  collisions and rows this tab just sent are merged in until the next poll. If the history
  request fails, the panel says so instead of pretending the list is complete.
- The BLE wire categories in `core/reports/report.mjs` are finer than the desk enum
  (`medical|safety|crowd|facilities|other`); mapping between them is the backend's job.
