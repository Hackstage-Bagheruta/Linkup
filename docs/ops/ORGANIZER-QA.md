# Organizer platform — manual acceptance checklist (v1)

Task: `9286c604` ORG-SEED (QA piece). Companion to `docs/ops/ORGANIZER-PLATFORM.md` v1, which lives on branch
`docs/organizer-platform-spec` (commit `e806092`) and is **not** on `main`.
Use this after ORG-BACKEND/ORG-WEB/ORG-IOS/ORG-ANDROID land. The desk and the phone must agree on **signed
frames**, not on a private JSON truth.

> **Status as of `main @ cd06f57`: NOT EXECUTABLE — the backend this checklist exercises is not on `main`.**
> Only `server/heatmap/` exists, serving `/health`, `/crowd`, `/heatmap`, `/organizer` and `/loc/{mailbox}`
> (`docs/ops/UPLINK-API.md` §4). There is no `server/org`, no database (the reference server keeps RAM-only state),
> and no `/org/v1` or `/device/v1` route, so §2–§8 describe the **intended** acceptance run rather than something a
> tester can perform today. Rows that depend on those routes are marked **PENDING**. For the same reason this
> document does not contradict `docs/ops/UPLINK-API.md`: that contract freezes the *shipped* surface and states
> that `/announcements` and every non-§4 endpoint "do not exist". The independent `/device/v1` conformance harness
> is tracked separately as board task `1d93e33b` (CONFORMANCE-DEVICE); the mobile side as `4971d189` (ORG-ANDROID).

## 0. Preconditions

- **PENDING** — a backend serving the organizer desk is not on `main` (see the status note above). Once it exists it
  runs locally, or on `https://linkup.zuik.us.to` after the operator deploy, with the seeded fixtures from
  `organizer-web/fixtures/seed.json` — note that the deployed `server/heatmap/` is **stateless and has no database**,
  so "database/fixtures" here means the desk's seed file, not server-side persistence.
- Organizer key `key_id` 1 in both `org_keys.json` files; desk signing seed in the env, never in the repo.
- One iPhone and one Android phone with the current debug build; Bluetooth on, network **off** for the offline
  runs and on for the sync runs.
- Seed fixture: `organizer-web/fixtures/seed.json` (20 reports, 10 categories, 32 heat zones, 3 announcements,
  8 POIs; one expired and one zone-scoped announcement).
- No real attendee data anywhere; use the demo venue and fictional reports only.

## 1. Automated suites (run before touching a device)

```bash
# organizer-web pure logic + the deterministic seed
node --test organizer-web/domain.test.js organizer-web/seed.test.mjs
node organizer-web/generate_seed.mjs --check

# LOW-6 frame contract (reports/votes/resolve, categories 0..9, thresholds/TTLs)
node --test core/reports/report.test.mjs

# heat + blind mailbox + radar frame contracts
node --test core/heatmap/heatmap.test.mjs core/netloc/netloc.test.mjs core/radar/radar3.test.mjs
node --test server/heatmap/server.test.mjs

# when server/org exists — this must FAIL if it exists but ships no tests (a bare
# `node --test server/org/**/*.test.mjs` matches 0 files and exits 0, which reads as a pass)
if [ -d server/org ]; then
  tests=$(find server/org -type f -name '*.test.mjs')
  [ -n "$tests" ] || { echo "FAIL: server/org exists but contains no *.test.mjs"; exit 1; }
  node --test $tests
else
  echo "SKIP: server/org is not on main yet (spec branch docs/organizer-platform-spec)"
fi

# Android
cd android && ./gradlew :app:testDebugUnitTest :app:assembleDebug

# iOS (on a Mac with the simulator)
# iOS (on a Mac with the simulator). The .xcodeproj is NOT committed — generate it first from ios/project.yml:
cd ios && xcodegen generate && cd ..
xcodebuild test -project ios/LinkUp.xcodeproj -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 17e'
```

Record the commit SHA and the totals. Any skipped suite must say why (no SDK/device, etc.).

## 2. Desk — session and roles **PENDING** (needs `/org/v1`)

1. **PENDING** — open `/` on the desk host. Today that origin serves the **static prototype** (mock gateway, state in
   this browser only; `organizer-web/README.md`), not a login screen. Treat "login screen instead of the mock banner"
   as the post-backend expectation, and do not file the current banner as a bug.
2. Submit a wrong password → `401 unauthorized`, no session cookie/token stored; the form shows an error.
3. Submit the desk secret → session created; `GET /org/v1/whoami` shows the signer `key_id` and its 8-hex
   fingerprint.
4. In a second browser profile open the desk with a **read-only** role (if supported) → writes are `403`, reads work.
5. Log out → `DELETE /org/v1/session`; refresh keeps the desk logged out. A stale tab gets `401`, not a crash.

## 3. Desk — reports and resolution **PENDING** (needs `/org/v1`, `/device/v1/reports/active`)

1. With the seed loaded, the report list shows 20 reports, newest first; the status filter shows active,
   escalated, expired and resolved; every LOW-6 category 0..9 appears.
2. Search a category name and an area; the map pins and the list agree on the visible count.
3. Open a report: category, 6-decimal stored position (desk renders 4 dp), zone, created time, exact `yes`/`no`,
   threshold, status. No note/photo/severity/user id exists.
4. At/below/above threshold: a below-threshold report is `active`, an at/above one is `escalated` (Confirmed).
5. Click **Resolve** on an escalated report:
   - the API returns a signed RESOLVE frame (`msg_id`, `frame_hex`, `created_at`);
   - the state becomes `resolved` and the pin disappears;
   - resolving the same report again is idempotent (one RESOLVE frame, no duplicate count);
   - a phone that receives the frame via BLE or `/device/v1/reports/active` removes the dot.
6. Try an unsigned/foreign RESOLVE frame via the device API → rejected with the LOW-6 reason; no state change.
7. Expired report (`no > yes + 1` or TTL) is not on the map; it is visible behind the filter only.

## 4. Desk — announcements **PENDING** (needs `/org/v1`; frame checks in step 2 are BLE and can run today)

1. Compose an alert <=200 UTF-8 bytes; preview shows the text; publish returns `msg_id` + signed
   `frame_hex`/`frame_b64` and a signature status.
2. Confirm the frame with the phone's `org_keys.json`: `src_id == SHA-256(org_pk)[0..8]`, `key_id` 1..8,
   pure Ed25519 over header (hop 0) + payload; the phone shows the banner and does not accept a tampered body.
3. Compose a stage update with `stage`/`act` required and `next`/`queue_min`/`crowd` optional; >392 bytes must
   be refused; the stage widget picks the newest `created_at` per stage.
4. Publish a zone-scoped announcement (audience zones) only if the contract decision allows it; otherwise the
   UI must not offer it. In the seed, the zone-scoped record is visible to zones 0/1 only.
5. Expiry: an announcement with `expires_ts < now` is not rendered by the phone and is marked expired on the desk.
6. Check the default `ttl_sec` (1800) and that a desk cannot publish longer than the contract permits.
7. Announcement history shows who (`key_id`), when, `msg_id`, signature state; no edit/delete action exists.

## 5. Desk — heat and venue **PENDING** (needs `/org/v1` and `/device/v1/heatmap`; the `POST /organizer` half can run against `server/heatmap`)

1. Heat panel lists all 32 zones with level and reporter count; `unknown` (15) renders distinctly.
2. Set zone 0 to level 3; a phone fetching `/device/v1/heatmap` shows the override in the next snapshot; stale
   override older than 15 min no longer wins.
3. Clear the override; the next snapshot returns to the aggregated level (or unknown below 3 reporters).
4. Venue/POI editor lists the seeded POIs with mixed `open|busy|closed|moved`; patch one status, refresh, and
   confirm it persists and is visible on the map/list.
5. Stop the backend: the desk shows a stale-data banner and keeps the last snapshot; it must not show an empty
   venue or a fake "live" state. Restart and confirm the poll recovers with backoff.

## 6. Phones — report / vote / resolve **PENDING** (needs `/device/v1`; BLE-only steps in 1, 4–7 can run today)

Repeat on iOS and Android.

1. With sync **off/default** the app behaves exactly as before; no `/device/v1` request is made.
2. Turn the relevant opt-in on, with a fresh fix inside the bbox; submit a report. The phone posts a REPORT
   frame and the desk shows it within one poll. Repeat the same frame → idempotent, count does not double.
3. Offline: submit a report with network off. It queues locally and relays over BLE; bring a relaying phone
   online and confirm the desk receives the same frame once. Kill/relaunch the app → the queue survives or is
   documented; the report is not duplicated.
4. At <=50 m of an active/escalated report, the "Is this still valid?" prompt appears once; Yes/No becomes one
   VOTE frame; the reporter's own vote is ignored; a second vote does not change the count.
5. Resolve from the desk; the phone removes the dot after receiving the RESOLVE frame via BLE or sync.
6. Rate limit: a 4th REPORT inside 600 s gets `429`/local refusal; after the window it is accepted again.
7. Deny location permission: reports that need a fix are unavailable; the rest of the app (radar, messaging)
   still works. No crash, no empty report with a fake position.

## 7. Phones — announcements and heat **PENDING** where `/device/v1/*` is used; the BLE half runs today

1. An announcement published on the desk reaches the phone over BLE (verified frame) and/or
   `/device/v1/announcements`; the banner shows once, the history shows it once (dedup by `msg_id`).
2. Reconnect/retry does not duplicate the banner. An expired or tampered frame is dropped silently (log only).
3. A zone-scoped announcement is not shown outside its audience (if enabled by the contract).
4. Heat: with "Share crowd data" ON the phone posts a signed `/crowd` uplink and fetches the signed heat frame;
   with it OFF no uplink is sent. Stop the server → backoff, no crash, BLE radar unaffected.

## 8. Security and privacy spot checks **PENDING** for the `/org/v1`/`/device/v1` CORS row; the rest is checkable now

- No free text/photo/severity/user id in any report payload or desk response.
- No precise GPS in the desk: stored positions are 6 dp from the LOW-6 frame; desk renders 4 dp; no device/IP
  join, no IP+mailbox or IP+report logging.
- A RESOLVE/announcement/HEATMAP with a wrong `key_id`, wrong `src_id`, bad signature, expired `created_at`, or
  `key_id 0` is rejected before dedup/relay.
- v1 QR/own QR are refused by both phones (AUDIT-3); organizer key import asks for confirmation (AUDIT-2).
- Release builds contain no demo organizer seed/key (AUDIT-1) and no debug/test hooks.
- CORS: a desk on another origin cannot read `/org/v1`; a device token cannot call `/org/v1`; a desk token
  cannot call `/device/v1`.

## 9. Evidence to record on the task thread

- Branch + commit SHA; exact commands and totals (Node/Gradle/Xcode).
- Desk screenshots: login, report list + filters, detail + Resolve, announcement preview/sent, heat, POIs,
  stale banner.
- Phone screenshots/logs: report queued/online, vote prompt, announcement banner, resolve disappearance.
- Explicit list of anything not verifiable on this machine (e.g. no Android SDK, no UWB, no host install).
