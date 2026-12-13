# Status: what is merged, what is proven, what is not

Cut from `main` @ `cd06f57`. This file is deliberately unflattering: a judge who checks and finds a
gap we did not mention costs more than the gap itself.

## 1. Hosting — read this before saying “it runs”

There is **no hosted uplink backend**. `https://linkup.zuik.us.to/` serves a **static, older copy**
of the organiser desk prototype and nothing else: no API, no database, no report store, no
announcement gateway. Every API path we probed returns `404`:

```
GET https://linkup.zuik.us.to/                  -> 200   (static HTML, title "LinkUp · Organizer desk")
GET https://linkup.zuik.us.to/organizer-web/    -> 404
GET https://linkup.zuik.us.to/org/v1/session    -> 404
GET https://linkup.zuik.us.to/org/v1/reports    -> 404
GET https://linkup.zuik.us.to/device/v1/enroll  -> 404
GET https://linkup.zuik.us.to/api/heatmap       -> 404
GET https://linkup.zuik.us.to/api/board         -> 404
```

The uplink service that `deploy/uplink/RUNBOOK.md` says should be behind that host is not
there either — all five documented endpoints are absent:

```
GET https://linkup.zuik.us.to/health            -> 404
GET https://linkup.zuik.us.to/crowd             -> 404
GET https://linkup.zuik.us.to/heatmap           -> 404
GET https://linkup.zuik.us.to/loc/<mailbox>     -> 404
GET https://linkup.zuik.us.to/organizer         -> 404
```

Probed with `curl` from the build workstation on 2026-12-13; response header `server: cloudflare`,
`last-modified: 2026-12-12 20:17:38 GMT`. The hosted page's wordmark reads `LINKUP / ORGANIZER DESK`
while `organizer-web/index.html` in `main` reads `LinkUp / Organizer desk`, so the host is an older
snapshot, not this checkout. The desk we screenshot in this pack is served **locally** by
`python3 -m http.server 4173` from `main`.

## 2. Merged or not

| Area | Merged? | Where | Caveat |
|---|---|---|---|
| BLE relay / frames / dedup core | **merged** | `core/relay/`, `core/signal/`, `docs/SPEC.md` §4–§6, §10 | reference implementation in JS; the apps implement the same spec separately |
| Attendee app — iOS | **merged** | `ios/` | built and run on physical iPhone 15 Pro Max; not built in this docs-only task |
| Attendee app — Android | **merged** | `android/` | Gradle build; not built in this docs-only task |
| QR pairing | **merged** | `docs/SPEC.md` §8, `QrPayloadCodec.kt`, `ios/LinkUpTests/QRScannerTests.swift` | cross-platform *physical* pairing test still on hold → call it “implemented”, not “certified” |
| Offline map + meeting point | **merged** | `fixtures/map/nibiru.geojson`, `core/map/`, `core/meet/` | map is a licensed static fixture; no live tiles |
| Signed organiser announcements | **merged** | `docs/SPEC.md` §7, `core/reports/report.mjs`, `AnnouncementsController.swift`, `OrganizerKeyImport.kt` | no delivery service; a phone only receives what another phone relays |
| Attendee problem reports (LOW-6) | **merged** | `docs/spec/LOW-6.md`, `core/reports/report.mjs`, `IssueReportViews.swift`, `ReportProtocol.kt` | screens exist; **nothing delivers reports to an organiser** |
| Crowd estimate (HLL) | **merged** | `core/signal/windowed_hll.*`, `core/heatmap/` | a coarse range, not a head count |
| Organiser desk (browser prototype) | **merged** | `organizer-web/` (commits `0893c2b`, `5d1f985`) | mock service + mock gateway, local storage only, sample seed |
| Organiser backend service | **NOT merged** | `feat/org-backend` @ `049339c` | pending review; no deploy |
| Organiser web desk (real service edition) | **NOT merged** | `feat/org-web-desk` @ `be0de79`, `feat/org-seed` @ `2fa7cd5` | pending review |
| Organiser platform contract | **NOT merged** | `docs/organizer-platform-spec` @ `4cdb2dc` | contract still under review — do not quote numbers from it as shipped |
| Organiser app surfaces (iOS / Android) | **NOT merged** | `feat/org-ios` @ `f544b73`, `feat/org-android` @ `ae8502c` | pending review |
| Conformance suite | **NOT merged** | `test/org-conformance` @ `c53b267` | pending review |
| Uplink service (crowd aggregator, `/heatmap`, NET-LOC blind mailbox) | **merged, tested, NOT deployed** | `server/heatmap/server.mjs`, `deploy/uplink/` (systemd unit, nginx, env example) | `node --test server/heatmap/server.test.mjs` → 20 pass; nothing is hosted — see the 404s above |
| Live crowd data feeding a real heatmap | **not started** | `core/heatmap/heatmap.mjs`, `core/signal/windowed_hll.mjs` | aggregation exists and is tested; there is no deployed collector and no attendee data, so the heatmap on the judges page is a drawing |
| Crowd questions/points, real emergency dispatch, UWB/ultrasound ranging | **not started** | — | drawn on the judges page as labelled mockups only |

## 3. Proven how — commands actually run for this pack

Run from the repository root on this branch (`docs/judges-pack`, based on `main` @ `cd06f57`):

| Check | Result |
|---|---|
| `node --test core/*/*.test.mjs` | **127 tests, 127 pass, 0 fail** (`# pass 127`) |
| `node --test organizer-web/domain.test.js organizer-web/seed.test.mjs` | **12 tests, 12 pass** |
| `node organizer-web/generate_seed.mjs --check` | `organizer-web/fixtures/seed.json up to date` |
| `node --test server/heatmap/server.test.mjs` | **20 tests, 20 pass** |
| `python3 tools/test_calibrate.py` | `Ran 13 tests … OK` |
| `python3 tools/test_gate2_check.py` | `Ran 18 tests … OK` |
| `python3 tools/release_leak_sweep.py` | `RESULT: PASS - no demo key, LogV1, test-hook or debug-default leak found` |
| `python3 tools/test_release_leak_sweep.py` | `NEGATIVE CONTROL OK` (the sweep fails on injected leaks) |
| `python3 docs/judges/SHOTS/generate.py` | 7 images + manifest written; `--check` OK |

**Not run here, on purpose** (this task allows docs and generated images only):

* Android unit/instrumentation tests (`./gradlew test`, Robolectric) — no Gradle build in this task.
* iOS XCTest (`xcodebuild test`, e.g. `ios/LinkUpTests/IssueReportTests.swift`) — needs Xcode/macOS.
* Any physical pairing, relay or announcement test between two real phones.

So: core protocol behaviour is machine-verified here; **app UI behaviour is “merged and unit-tested
on each platform's CI, not re-verified for this pack”.** Say that, not “we ran everything”.

## 4. Screenshot provenance

| Image set | Source | Honest label |
|---|---|---|
| `docs/judges/SHOTS/*.png` | generated from this checkout by `docs/judges/SHOTS/generate.py` | desk runs on `organizer-web/fixtures/seed.json`; nothing is hand-collected |
| `docs/ui-ref/ios/*.png` (used by the page) | physical iPhone 15 Pro Max captures at `main @ 13f652f` | **516 commits older than this pack**; on-screen wording may differ from the demo phones |
| forward-looking ideas (heatmap) | CSS drawing inside `judges-showcase/index.html` | fictional values, marked `FUTURE IDEA` / `PLACEHOLDER · NOT LIVE` |

The two forward-looking mock screenshots that shipped with the old
`feat/judges-web-reporting-mockups` branch (`screenshots/mobile-future.png`,
`screenshots/web-mobile-future.png`) were **deleted** in this pack: a judge must never be shown a
mock that looks like a shipped screen. The 692-line `web-demo/` single-file reporting app from that
same branch was **dropped** as well — it competed with the real `organizer-web/` desk, which is the
thing we can actually run.

## 5. The URL to give a judge

Nothing. There is no public instance to hand out, and the static desk at
`https://linkup.zuik.us.to/` is an older snapshot with a 404 API behind it. For a judge who wants to
poke at it themselves, give this instead:

```sh
git clone <repository> && cd <repository>
python3 -m http.server 4173          # then open http://127.0.0.1:4173/organizer-web/
```

and point them at `docs/judges/PACK.md` for the commands that prove the rest.
