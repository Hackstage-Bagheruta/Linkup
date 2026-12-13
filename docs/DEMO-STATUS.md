# DEMO-STATUS — what actually works at origin/main right now

- **Task:** `34d3ff40` (DEMO-STATUS-SNAPSHOT)
- **Base:** `origin/main` = `d6725aee2b4ff43938e2c8605bbda2968b316217` ("Merge
  review/c621606-fakefire-rebased @ 6327f6f"), read 2026-12-13 ~05:0x UTC. Docs-only task: no code
  changed.
- **Rule of this page:** every ✅ needs a *named test file and a count I ran*, or it says
  "written, not executed". Nothing here is promoted from "merged" to "works on a phone".
- **Companion pages:** `docs/DEMO.md` (3-minute script), `docs/TEST_MATRIX.md` (manual device matrix —
  **its device-result columns are still empty**), `docs/judges/STATUS.md` (§1–§5, cut at `cd06f57`,
  now partly stale — see §6 here).

---

## 1. The live organizer desk (URL + logins)

| Fact | Value | How checked (this branch) |
|---|---|---|
| Desk URL | **https://linkup.zuik.us.to/** | `curl -sS -o /dev/null -w '%{http_code}' https://linkup.zuik.us.to/` → **200**, title `LinkUp - organizer desk` |
| Same desk, explicit path | **https://linkup.zuik.us.to/organizer-web/** | → **200** |
| Desk API is real, not a static snapshot | `POST /org/v1/session` with a bogus user → **401 `{"error":"unauthorized"}`** (a missing route returns 405/404, not 401) | `curl -sS -X POST -H 'Content-Type: application/json' -d '{"user":"nobody","password":"wrong"}' .../org/v1/session` |
| Reports require auth | `GET /org/v1/reports` → **401** | same |
| Desk login user | **`mara.desk`** (role `organizer`; `install.sh` default user is `lead`, so this install was provisioned explicitly) | dispatch note msg `9522` on the bus; `deploy/org/install.sh:56` for the default |
| Desk password | **not in the repo and not on the bus** — generated once (36 hex), printed once at install, held by the operator as `/root/desk.txt` on the host | `docs/ops/ORG-DEPLOY.md` §4 and line 247 |
| Heat/uplink feed | **NOT deployed**: `GET /health` → **404 `not found`**, `GET /heatmap` → **404** | `curl` above; matches `docs/ops/DEPLOY.md` "the Proxmox install is an operator action" |

**I could not verify a successful desk login** (no password, and I must not go near the deploy).
The desk *serving* + *API answering 401* is verified; "someone logs in with `mara.desk` at 10:00"
is an operator rehearsal step, not a claim this page makes.

> Consequence for stage: the desk is **live** and the heat feed behind it is **down**, which is the
> exact case `a127d2b` ("organizer desk stays Live when only the heat feed is down", task `2f2c2217`)
> was merged for. Do not promise a live crowd map on the projector — see §4.

---

## 2. Attendee-facing features

Legend: **WORKS** = protocol/unit behaviour machine-verified on this tree. **WORKS-WITH-CAVEAT** =
verified, but a named part of the claim is not. **NOT READY** = do not put it on stage.

### 2.1 Radar / BLE proximity (F2) — **WORKS** (core + unit), radio runs manual

Merged: `core/relay/`, `core/radar/`, `docs/SPEC.md` §4–§6 (relay + dedup + TTL, `max_hops ≤ 2`).

| Evidence | Count |
|---|---|
| `node --test core/radar/radar3.test.mjs radar6.test.mjs fuse.test.mjs warmth.test.mjs assist.test.mjs indoor_fix.test.mjs rssi_est.test.mjs walk.test.mjs compass.test.mjs` | radar3 **10**, radar6 **18**, fuse **12**, warmth **13**, assist **5**, indoor_fix **21**, rssi_est **8**, walk **16**, compass **11** |
| `core/relay/relay.test.mjs` (dedup / hop / TTL) | **17** |
| `core/signal/signal.test.mjs` + `windowed_hll.test.mjs` | **15** + **6** |
| Android `Radar3ModelTest` / `Radar6ModelTest` (JUnit XML) | **14** / **10** |

Caveat: these are *models and codecs*. The three-phone `A → B → C` walk in `docs/DEMO.md` §1.2 is a
**human-run** step; `docs/TEST_MATRIX.md` Gate-2 rows have no filled result columns on this tree.

### 2.2 Find compass + bands + wedge — **WORKS-WITH-CAVEAT**

Merged: `7034548` (LIVE Find distance bands + ±sigma wedge, core + iOS), `264f1b0` (iOS live arrow +
wedge with no pin when the bearing is known), `5f5b49a` (Android bands + wedge, task `#9044`),
`13b4c3b` (Android Compass tab + dial), `e922761` (iOS Compass tab + dial).

| Evidence | Count |
|---|---|
| `core/radar/compass.test.mjs` | **11** |
| Android `protocol.FindWarmthTest` | **21** |
| Android `Radar6FindControllerTest` / `Radar6FindWordingTest` / `Radar6HeadingAccuracyTest` / `Radar6TurnCaptureTest` / `Radar6ContradictionTrackerTest` | **9** / **6** / **3** / **5** / **4** |
| Android `signal.Radar1DirectionTest` / `Radar6UiMappingTest` / `CompassStateTest` / `Radar6CanvasLayoutTest` | **10** / **8** / **4** / **4** |
| Android `ble.Radar6FindWordingTest` / `RadarOneWayVisibilityTest` | **6** / **5** |
| iOS `FindCompassVectorTests.swift` | **11** tests *written, not executed here* (no Xcode on this host) |

**The caveat that matters on stage:** the arrow being absent is *correct behaviour*, not a bug. From
alex-claude's real device logs (3 iPhones, ~25k events each; bus msg `9521`): `radar_plot` **769**
total, `bearing=true` **only 12 (1.6%)** — indoors at 1–5 m, GPS distance is `≤ 2u`, the arrow is
correctly hidden and RSSI contradicts GPS (`rssi_override=true` in ~60%). **The band text and the ring
are what you demo.** Never point at a stage where you expect a compass arrow at 3 m.

### 2.3 PIN-1 pins — **WORKS** (core + unit)

Merged: `3d48cd3` (spec + core + 96 vectors), `41fb7e3` (rounding/`isArrived` follow-up), `4320743`
(arrow always outside 3 m, `bleCloseRange` inside 15 m), `eb7581e` (Android v1.1), `e922761` (iOS
v1.1), `70bf404` (vectors pin `arrived_m` / `ble_handoff_m`, `d==15` boundary).

| Evidence | Count |
|---|---|
| `core/meet/pin_link.test.mjs` / `core/meet/meet_link.test.mjs` | **16** / **4** |
| Android `protocol.PinLinkTest` / `PoiMeetingMessageTest` | **7** / **8** |
| iOS `PinLinkTests.swift` | **13** *written, not executed here* |

Caveat: pin + consent card are unit-tested; no two-phone field run is recorded anywhere on this tree.

### 2.4 QR pairing, including crossed scans — **WORKS-WITH-CAVEAT**

Merged: `719da31` (QR pairing: *crossed scans agree on one exchange*, rescan/cancel no longer break
it, faster initiator delivery, camera/QR display fixes — iOS + Android), `435fccf` (SPEC §8.1 QR
**v2-only**, v1 rejected, no fallback toggle), `bc99b66` (one "Added <name>" banner, no duplicates).

| Evidence | Count |
|---|---|
| Android `protocol.QrPairingFixTest` / `QrScanPolicyTest` / `ui.QrScanFrameSizeTest` | **7** / **3** / **4** |
| Android `protocol.PairingAckPolicyTest` / `Low2PairingV13Test` | **12** / **9** |
| iOS `Low2PairingV13Tests.swift` / `PairingAckDeliveryTests.swift` | **14** *written, not executed here* (+ `PairingPromptPresentationTests.swift`) |

**Caveat — this is the biggest honesty gap in the whole demo:** *cross-platform physical* QR pairing
is still on hold (`docs/judges/STATUS.md` §2: "call it **implemented**, not **certified**"). The code
path for crossed scans is unit-tested; a real iPhone camera reading a real Android screen in venue
light on this build is not. Rehearse it early, and have the pre-paired backup profile ready — that is
exactly what `docs/DEMO.md` §1.1 Spare D and the "backup pre-paired toggle" are for.

### 2.5 Alerts tab — **WORKS** (parity landed, unit-tested)

Merged: `04a9691` (Android third tab **Alerts**, `43fe361`), `15944a9` (iOS third tab **Alerts**,
`51df252`), `95a4ebf0` (STAGES tab title parity).

| Evidence | Count |
|---|---|
| Android `AnnouncementsNavigationTest` / `ble.AnnouncementsBroadcastRelayTest` | **4** / **2** |
| iOS `AnnouncementsTests.swift` | **9** *written, not executed here* |

### 2.6 Heat grid (F3 crowd) — **WORKS-WITH-CAVEAT**

Merged: `c369e19` (HEAT v2 grid server: `POST /grid` + `GET /grid?cell=` behind `HEAT_GRID=1`, signed
4×4 region frames, v1 untouched), `159f3ff` (Android: grid render + BLE v2 + `POST /grid` signed with
the crowd key, `40e24e8`), `24d743e` (iOS: grid codec, `POST /grid`, `GET /grid` + BLE v2 relay, grid
on every venue, `21e7b94`).

| Evidence | Count |
|---|---|
| `core/heatmap/grid.test.mjs` / `crowd_key.test.mjs` | **26** / **4** |
| Android `HeatGridTest` / `HeatGridSyncTest` / `GridUplinkTest` / `HeatmapProtocolTest` / `HeatmapSyncTest` | **11** / **6** / **4** / **7** / **5** |
| `core/heatmap/heatmap.test.mjs` | **10** |
| Server e2e `node server/heatmap/verify_local_e2e.mjs` | **14/14 steps**, incl. `HEAT_GRID=1`: 3 v2 uplinks → `GET /grid` region frame `204` ×3 then **429**, cell `239070057917` level 3, frame 116 B, ttl 300 |
| iOS `HeatGridTests.swift` | **19** *written, not executed here* |

Caveats: (a) the `/grid` routes **do not exist unless `HEAT_GRID=1`** is set on the server
(`server/heatmap/server.mjs:12`), and the deployed host has **no `/health`** → **no `/grid` in
production today**; (b) what the apps demo is BLE relay + a locally-run server, not a hosted feed;
(c) HLL is a **coarse range, not a head count** — say "a few hundred nearby", never "312 people".

### 2.7 Attendee reports (LOW-6) — **WORKS-WITH-CAVEAT**

Merged: `core/reports/report.mjs` (LOW-6 reference: `BCAST` kinds REPORT `0x03` / VOTE `0x04`
self-signed, RESOLVE `0x05` organizer-signed), plus `server/org/` desk-side ingest.

| Evidence | Count |
|---|---|
| `core/reports/report.test.mjs` / `venue_bounds.test.mjs` | **8** / in the 55-group |
| Android `ReportProtocolTest` / `FieldReportEndToEndTest` / `FieldReportAssetBoundsTest` | **9** / **8** / **1** |
| iOS `IssueReportTests.swift` | **18** *written, not executed here* |
| Desk side: `node --test server/org/server.test.mjs` / `server/org/conformance.test.mjs` | **33** / **62** |

**Caveat:** the desk exposes `/device/v1/enroll`, `/device/v1/frames`, `/device/v1/reports/active`,
`/device/v1/announcements` (`server/org/server.mjs:283–286`) and they are tested — but **no Android or
iOS source on this tree calls `/device/v1`** (grep of `android/app/src`, `ios/LinkUp`,
`organizer-web` returns nothing). So a report travels **phone → phone as a signed BCAST** and reaches
the desk only through that API, not from the app. Do not demo "my report appeared on the desk".

### 2.8 Signed organizer announcements — **WORKS-WITH-CAVEAT**

Merged: `docs/SPEC.md` §7 (Ed25519 over the signed bytes), `core/reports/report.mjs`, iOS
`OrganizerKeyImport` + `AnnouncementsController`, Android `OrganizerKeyImport`.

| Evidence | Count |
|---|---|
| Android `AnnouncementsBroadcastRelayTest` / `ReleaseOrganizerKeyTest` / `AnnouncementsNavigationTest` | **2** / **3** / **4** |
| iOS `OrganizerKeyImportTests.swift` / `AnnouncementsTests.swift` | *written, not executed here* (**9** in AnnouncementsTests) |

**Caveat:** a phone drops every desk frame whose `key_id`/public key it does not carry
(`docs/SPEC.md` §7.2; `docs/ops/DEPLOY.md`: "the app builds must then trust that `key_id` or they drop
every `/heatmap` frame"). The installed desk **derives its own signing key at install time** — so the
demo phones must be re-keyed with `org_keys.json` from *that* install. Verify key_id before you claim
a signature works.

### 2.9 UWB spike inside LinkUp — **NOT READY** (gated code only; nothing ranges)

On this tree: `ios/LinkUp/Radar/RadarUWBCoordinator.swift`, `ios/LinkUpTests/RadarUWBTests.swift`,
`core/uwb/uwb.mjs` + vectors, `android/.../radar/JetpackPrecisionRadio.kt` +
`PrecisionRangingTest.kt`, `docs/spec/UWB-CAPABILITY.md`, `docs/spec/UWB-FINDING.md`,
`docs/ops/UWB-FIELD-TEST.md`.

| Evidence | Count |
|---|---|
| `core/uwb/uwb.test.mjs` + `tools/ranging/motion_bearing_sim.test.mjs` | **13** (6 + 7) — contract/vector level |
| Android `radar.PrecisionRangingTest` (in the 650) | **5** |
| iOS `RadarUWBTests.swift` | **12** *written, not executed here* |
| vectors: `node tools/check_vectors.mjs` | `OK core/uwb/gen_uwb.mjs`, **20/20 generators** reproduce |

**Why it is not ready — three independent blockers, all quoteable:**
1. **The flag is OFF by default.** `RadarUWBCoordinator.swift:6` — "OFF by default until physical
   2-iPhone verification completes; enable via UserDefaults" key `linkup.radar2Uwb.v1`.
   Android: `android/UWB-validation.md` — "The platform-local `androidPrecisionRanging` factory
   defaults to disabled, so the app does not open a ranging session or prompt for a permission."
2. **The token exchange is deliberately unwired on both platforms.**
   `docs/ops/UWB-FIELD-TEST.md` §0: "**Neither platform can start a UWB session in this commit.** Both
   sides are built, gated and unit-tested; on both sides the token exchange is deliberately unwired."
   Android passes `uwb = null`; `PrecisionRanging.kt` has `deviceValidationApproved = false`,
   `exchange = null`.
3. **No field run exists.** alex-claude's 3-iPhone jsonl: "the spike logs only in RAM, there are
   **NO UWB events** in the jsonl, so the field test (Samples with a direction) is still to be done"
   (bus msg `9521`).

---

## 3. What I actually ran (exact commands, real counts) — `origin/main` = `d6725ae`

All from a clean worktree of `origin/main`, `TMPDIR=$HOME/.cache/tmp`:

```
node --test core/signal/{signal,windowed_hll,cal2_rssi}.test.mjs core/meet/{meet_link,pin_link}.test.mjs \
  core/radar/{radar3,radar6,fuse,warmth,assist,indoor_fix,rssi_est,walk,compass}.test.mjs core/netloc/netloc.test.mjs
  -> # tests 166 # pass 166 # fail 0
node --test core/heatmap/heatmap.test.mjs core/reports/report.test.mjs core/map/venues.test.mjs core/relay/relay.test.mjs core/reports/venue_bounds.test.mjs
  -> # tests 55 # pass 55 # fail 0
node --test core/heatmap/grid.test.mjs core/heatmap/crowd_key.test.mjs      -> # tests 30 # pass 30 # fail 0
node --test core/uwb/uwb.test.mjs tools/ranging/motion_bearing_sim.test.mjs -> # tests 13 # pass 13 # fail 0
node --test core/vectors.test.mjs                                           -> # tests 6  # pass 6  # fail 0
node --test tools/vector_dependency.test.mjs                               -> # tests 4  # pass 4  # fail 0
node --test tools/parity/parity.test.mjs                                    -> # tests 3  # pass 3  # fail 0
node --test tools/venue_fallbacks.test.mjs                                  -> # tests 4  # pass 4  # fail 0
node --test organizer-web/{domain,seed,api,poll,labels,a11y}.*              -> # tests 86 # pass 86 # fail 0
node --test server/org/server.test.mjs                                      -> # tests 33 # pass 33 # fail 0
node --test server/org/conformance.test.mjs                                 -> # tests 62 # pass 62 # fail 0
node --test tools/org_device_roundtrip_guard.test.mjs                       -> # tests 6  # pass 6  # fail 0
node --test server/heatmap/server.test.mjs                                  -> # tests 40 # pass 40 # fail 0
node tools/check_vectors.mjs        -> 20/20 generators reproduce their committed vectors
node server/heatmap/verify_local_e2e.mjs -> 14/14 steps passed (node 22.23.4 linux/x64)
python3 docs/spec_examples.py                                              -> OK
python3 fixtures/generate.py --check                                       -> OK
python3 fixtures/test_vectors.py                                           -> Ran 5 tests, OK
python3 -m unittest tools/test_{calibrate,gate2_check,release_leak_sweep,field_check}.py
  -> Ran 63 tests, OK
python3 tools/map/build_map.py --check && python3 tools/map/test_build_map.py
  -> OK: nibiru.geojson valid MAP-v1 & deterministic byte-match (137 features, 54584 B)
python3 tools/map/build_venues.py --check && python3 tools/map/test_build_venues.py
  -> OK: halo.geojson (17 features, 9371 B) & venues.json (3 venues)
python3 tools/release_leak_sweep.py                 -> sweep: 11 PASS, 0 FAIL, 1 SKIP / RESULT: PASS
python3 tools/release_leak_sweep.py --negative-control -> NEGATIVE CONTROL OK (fails on injected leaks)
```

**One reproducible gotcha, not a defect:** running `node --test core/vectors.test.mjs
tools/vector_dependency.test.mjs` in **one** invocation gives `# tests 10 # pass 9 # fail 1`; the same
two files as **two** invocations give 6/6 and 4/4, and with `--test-concurrency=1` the combined run is
10/10. The generator-reproduce test races the dependency guard's generator re-run. CI runs them as two
separate steps, so CI is green — **run them separately.**

**Android (I did not re-run Gradle; another worker did, and I re-parsed their artifacts):**
`teodor-extra15-vibe`, task `e3681c4e` (bus msg `9525`), at `origin/main` `24d743e`:
`:app:testDebugUnitTest :app:testReleaseUnitTest :app:assembleRelease` → `BUILD SUCCESSFUL in 1m 35s`,
**debug 105 suites / 650 tests / 0 failures / 0 errors**, **release 106 suites / 654 tests / 0
failures** (the +4 is `Audit5ReleaseVariantLogPrivacyTest`, release-only), APK
`app-release-unsigned.apk` 57,793,669 B. I re-parsed the JUnit XMLs myself
(`~/.cache/wt-maingreen/android/app/build/test-results/testDebugUnitTest/`): **105 suites, 650 tests,
0 failures, 0 errors** — matches. Delta `24d743e..d6725ae` touches **no** `android/`, `ios/` or `core/`
file (`git diff --name-only` → 14 files, all `organizer-web/`, `server/org/`, `tools/`, `docs/`, CI),
so those Android numbers still describe this tree.

---

## 4. What NOT to claim (read this out loud before stage)

| # | Do not say | Why (evidence) |
|---|---|---|
| 1 | **"UWB ranging works / here's the direction"** | Neither platform can start a session: token exchange deliberately unwired, Android passes `uwb = null`, `PrecisionRanging.kt` has `deviceValidationApproved = false` / `exchange = null` (`docs/ops/UWB-FIELD-TEST.md` §0). Flag OFF by default on iOS (`linkup.radar2Uwb.v1`) and Android (`androidPrecisionRanging`). |
| 2 | **"iPhone UWB direction has field numbers / a wire frame"** | It does not. `RANGE 0x08` is **DRAFT, not normative**; in today's `docs/SPEC.md` §5.1 `0x08` is "Other → **drop**" (`docs/spec/UWB-FINDING.md`:17, :249 — the token path is "**blocked on the lead's yes/no**"). There is no approved on-wire field for the Nearby Interaction discovery token, so no ranging parameters can cross the radio yet. Task `b3f7d823` (SPIKE-COPY-RESULTS) exists precisely because field numbers still have to be **pasted off the phone by hand**. |
| 3 | **"Android UWB has been run on a radio"** | It has not. `docs/ops/UWB-FIELD-TEST.md`: "The Android pair experiment is **hardware-blocked**"; `android/UWB-validation.md` ends "**No physical test results are recorded here.**"; there is no Android UWB spike on main (task `f6d5e49e` ANDROID-UWB-REBASE is still **OPEN**, static only). Only `PrecisionRangingTest` (5 unit tests) exists. |
| 4 | **"We have UWB samples from the field"** | Zero. "NO UWB events in the jsonl" across 3 iPhones, ~25k events each (bus msg `9521`); the spike logs to RAM only. |
| 5 | **"The compass points at your friend indoors"** | Real logs: `bearing=true` in **12 of 769** `radar_plot` (**1.6%**). At 1–5 m GPS cannot produce a bearing (`d ≤ 2u`), RSSI contradicts GPS ~60% of the time, and the arrow is **correctly hidden**. Show the band text, the ring, and the wedge — never promise the arrow. |
| 6 | **"The live crowd heatmap is up"** | `https://linkup.zuik.us.to/health` → **404**, `/heatmap` → **404**. The uplink/grid service is **not deployed**; `/grid` routes only exist with `HEAT_GRID=1`. The desk is live; the feed behind it is not. (The desk does stay "Live" with the feed down — `a127d2b`.) |
| 7 | **"My report/announcement landed on the organizer desk"** | No app on this tree calls `/device/v1/*`; reports travel phone→phone as signed BCAST. The desk API exists and is tested (33 + 62), it just has no app-side uploader. |
| 8 | **"QR pairing is certified cross-platform"** | `docs/judges/STATUS.md` §2: crossed-scan logic is unit-tested, the **physical** iPhone↔Android pairing test is still on hold. Say "implemented and unit-tested", not "certified". |
| 9 | **"X hundred people are here"** | HLL windowed estimate = **coarse range**, not a head count (`core/signal/windowed_hll.mjs`). |
| 10 | **"The release APK is ready to install"** | It is `app-release-unsigned.apk` — **unsigned**, no release signing config on main. Demo from `app-debug.apk` / Android Studio. |
| 11 | **"We ran everything"** | No. I ran zero iOS XCTest, zero instrumented/androidTest, zero physical radio runs. See §5. |

### What TO say on stage (safe phrasing)

- "All of this runs **phone to phone, in airplane mode, with zero cloud** — the protocol is
  `docs/SPEC.md` v1.3.1, the signal math is a deterministic Kalman filter and a HyperLogLog, **no ML**."
- "The relay is store-and-forward, **max 2 relays**, with dedup and TTL — the Hop Trace shows
  `A → B → me`." (verified: `core/relay/relay.test.mjs` 17/17, SPEC §6)
- "QR pairing establishes the key locally — **no server, no account**."
- "Where we can't know the direction, we **say so** instead of drawing a fake arrow." (this is
  literally true and demos well: bands + `~` + ring fallback)
- "The organizer desk is a real service — it's answering auth right now at linkup.zuik.us.to; the
  crowd uplink behind it is the next deploy, not today's."

---

## 5. What I could NOT verify (say this, not "it's all green")

1. **No iOS build or test.** This host is Linux with **no `swiftc`/`swift`/`xcodebuild`**. The 62
   files / **574** `func test` in `ios/LinkUpTests/` (incl. `HeatGridTests` 19, `IssueReportTests` 18,
   `Low2PairingV13Tests` 14, `PinLinkTests` 13, `RadarUWBTests` 12, `FindCompassVectorTests` 11,
   `AnnouncementsTests` 9, `CompassDialTests`) are **written, statically counted, and not executed**.
   Task `31957869` (IOS-VECTORS-CERT) exists because of this gap.
2. **No Gradle run by me.** The 650/654 figure is another worker's run at `24d743e`; I re-verified the
   JUnit XML on disk and that `24d743e..d6725ae` touches no `android/`/`ios/`/`core/` file. I did not
   compile at `d6725ae` myself (exclusive Java lane, and speed mattered).
3. **No instrumented / androidTest, no Robolectric device pass** was re-run here.
4. **No physical radio run of any kind** — no BLE relay, no QR scan, no UWB, no compass, no
   airplane-mode rehearsal. `docs/TEST_MATRIX.md` Gate-2 result columns are empty on this tree; so is
   `docs/DEMO.md` §6.3 (5 rehearsal rows, all `__:__` / `PASS / FAIL` unfilled).
5. **Desk login not exercised** (no password; §1).
6. **The AI-denied / permission-denied UWB rows** in `android/UWB-validation.md` and
   `ios/UWB-validation.md` are test *targets*, explicitly "not claims about tested phones".
7. `docs/judges/STATUS.md` §2 rows saying the organizer backend/web/conformance are **NOT merged**
   are **stale as of `d6725ae`** — `server/org/` is on main and runs in CI (33 + 62 + 6 green here).
   Its §1 hosting paragraph is also stale: the desk now serves a real API (401, not 404). Don't quote
   `STATUS.md` §2/§1 to a judge without this correction.

---

## 6. One-line summary for the lead

Protocol and pure logic: **green and machine-verified on `d6725aee2b4ff43938e2c8605bbda2968b316217`**
(**508** node tests + **68** python tests + 650/654 Android unit tests, **0 failures**). **Apps on a
phone: unit-tested, not field-certified.**
**UWB: gated code, unwired token exchange, no wire field numbers, no radio run — do not demo it.**
**Live desk: up at https://linkup.zuik.us.to/ (user `mara.desk`, password with the operator); the
heat/uplink feed behind it is not deployed.**
