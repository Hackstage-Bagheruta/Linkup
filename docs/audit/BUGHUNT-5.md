# BUGHUNT-5 — Privacy & Test-Quality Audit

- **Task:** `5dfd3409`
- **Audited commit:** `origin/main @ bc763f3` (after `FIND-COMPASS` iOS+Android and `ORG-STACK` merges)
- **Branch:** `audit/bughunt-privacy-tests` (audit report only; zero code changes in this branch)
- **Scope:** Part A (Privacy: persistence, logging, egress, BLE exposure, Release debug-stripping, AUDIT-X gaps) and Part B (Test Quality: silent skips, tautological assertions, `try?` swallowing, CI filter/exit-0 gaps, with executed mutation proofs).
- **Note on prior handoff:** Incorporates and independently re-verifies all leads handed over by `teodor-mistral` (`#8913`, `audit/bughunt-5-evidence @ ae29c99`) on `bc763f3`, extends P1 to iOS (`AppState.swift:2347`), identifies the AUDIT-X iOS `EventLogger` gap, and completes Part B across Android, iOS, core/server JS, and `.github/workflows/ci.yml` with executed Gradle/regex mutation proofs.

---

## Part A — Privacy Audit

### A.1 Spec Invariants Verified Clean

| Invariant | Verification on `bc763f3` | Status |
|---|---|---|
| `LOC` never relayed (`maxHops == 0`) | `android/.../protocol/FrameCodec.kt:238` (`type.isDirectOnly && maxHops != 0` rejected); `LinkUpBleService.kt:1096` direct-only dispatch; iOS `RelayEngine` direct-only gate. | **PASS** |
| `shareCrowdData` / crowd uplink default OFF | Android `uplink/UplinkOptIn.kt:34` (`getBoolean(KEY_CROWD_SHARING, false)`); iOS `AppState.swift:660` (`userDefaults.bool` default `false`). | **PASS** |
| `NET-LOC` default OFF | Android `uplink/UplinkOptIn.kt:41` (`getBoolean(KEY_NET_LOCATION, false)`) & `LinkUpBleService.kt:258` (`enabledByUser = false`); iOS `AppState.swift:663-670` (`default false`). | **PASS** |
| `shareIssueReportsOnline` default OFF | `UplinkOptIn` / `OrgSyncScheduler` opt-in gate default `false` (verified on `4971d189` and `main`). | **PASS** |
| Android `LOG-v1` debug-gated | `android/.../ble/LogV1.kt:210` (`enabled = false` default); `LinkUpBleService.kt:532-536` (`enabled = BuildConfig.DEBUG`). | **PASS** |
| Android `Log.*` in `src/main` | Only 4 calls: `LinkUpBleService.kt:2704, 2715` (`Log.w` exception class/msg), `LinkUpBleService.kt:2930` (behind `ReleaseLogPolicy.emitLogcat` debug gate), `ReportProtocol.kt:159` (`Log.e` exception class name only). Zero coords/keys/names/report text. | **PASS** |
| No 3rd-party analytics / crash / telemetry | Zero hits for `firebase|crashlytics|sentry|bugsnag|amplitude|datadog` in `android/app/build.gradle.kts`, `ios/project.yml`. Single HTTPS uplink host (`UplinkConfig.kt:9, 20, 40-56`). | **PASS** |
| `NET-LOC` blind mailbox crypto | Rotating per-pair epoch HMAC mailbox path + AEAD body (`NetLocProtocol.kt:45, 157, 253`; `AppState.swift:1241-1317`); nginx disables access log (`deploy/uplink/linkup-uplink.conf:132`). | **PASS** |
| Android `allowBackup="false"` | `android/app/src/main/AndroidManifest.xml:52`. | **PASS** |
| RAM-only ephemeral stores | `Radar6FixHistory.kt:10`, Android `ReportStore` (`LinkUpBleService.kt:220`), `NET-LOC` mailbox state. | **PASS** |

### A.2 Persisted Data & Logging Inventory

| Platform | Store / Sink | Location (`file:line`) | Fields Stored / Emitted | Retention / Protection |
|---|---|---|---|---|
| Android | `SharedPreferences("linkup_identity")` | `ble/LocalIdentityStore.kt:18, 101-127` | `user_id_hex`, `ed25519` seed, `x25519` privkey, display name | Plaintext `MODE_PRIVATE` (no Android Keystore encryption); `allowBackup=false`. **See P4.** |
| Android | `SharedPreferences("linkup_report_key")` | `ble/AnonymousReportKeyStore.kt:21-42` | 32-byte Ed25519 anon report seed (reused for crowd uplink!), `own_report_times_v1`, `prompted_reports_v1` | Plaintext `MODE_PRIVATE`; never rotates. **See P1, P4.** |
| Android | `SharedPreferences("linkup_uplink", "heatmap", notif)` | `uplink/UplinkOptIn.kt:22-41`, `MainActivity.kt:549-573` | Boolean opt-in & prompt flags only | `MODE_PRIVATE`; non-sensitive booleans. |
| Android | App files (`files/`) | `ConversationHistoryStore.kt:568`, `FileSeenSetStore`, `PeerSessionRegistry`, `OrganizerKeyImportCoordinator`, `LogV1.kt` | `messages/history_v1.dat`, `friends/paired_v1.dat`, `orgkeys/imported_v1.json`, `relay/seen_dedup_v1.dat`, `pairing/replay_v1.dat`, `logs/linkup-log-v1.jsonl` (5 MB ring, debug-only) | `messages/history_v1.dat` has no retention cap/TTL. `LogV1` debug-gated. |
| Android | In-memory UI log ring (`appendLog`) | `ble/LinkUpBleService.kt:2840-2846, 2941-2950` | 120-line RAM ring containing pairing SAS (`:1031, :1044`), friend display names (`:995, :1031, :1044`), 8-hex peer/own IDs (`:648, :977, :980, :1036, :1044, :1049, :2941-2950`) | RAM-only (dies with process), but **not debug-gated** in Release. **See P5.** |
| iOS | Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) | `Protocol/PairingCrypto.swift:135-137`, `Protocol/AnonymousReportKey.swift:40-59`, `LocationSharingEngine.swift` | Ed25519/X25519 device keys, anon report key (reused for crowd uplink!), LOC seq counters | Hardware-backed Keychain; **P1 key reuse still applies.** |
| iOS | `UserDefaults.standard` | `AppState.swift:588-595, 2573-2616, 3238-3324` | `userId`, `displayName`, `pairedFriends`, `scannedOrgKeys`, `readAnnouncementIds`, **`linkup.issueReportFrames.v1` (raw REPORT frames with `lat_e6/lon_e6`, up to 1024 entries)**, `ownIssueReportTimes`, voted/prompted IDs, opt-in booleans | Plaintext `UserDefaults`; `issueReportFrames` persists exact GPS of own + relayed reports. **See P2.** |
| iOS | `Documents/linkup-events.jsonl` | `Logging/EventLogger.swift:67, 172-187`, `AppState.swift:696, 752, 762` | 5 MB ring JSONL with full 16-hex `dev` (`user_id`), `src`/`dst`/peer IDs, relay/BLE/HLL events | **No `#if DEBUG` gate, no `enabled` flag.** Persists in Release builds. **See P3.** |
| iOS | `NSLog` in `ios/LinkUp` | `PairingCrypto.swift:188, 201`, `LocationSharingEngine.swift:482, 488, 499` | Keychain/encode error status codes only | No keys/coords/names; acceptable error diagnostics. |
| BLE (Both) | GATT `IDENTITY` characteristic | `ble/LinkUpGattServer.kt:169-172`, `protocol/IdentityCodec.kt:49-60`, `docs/SPEC.md:46` | 8-byte permanent `user_id` + display name, open `PROPERTY_READ` (unencrypted, unauthenticated) | **Spec-mandated discovery mechanism** (not an implementation bug), but allows any passive BLE scanner to link MAC rotations to a permanent named ID. |
| Server / Nginx | Uplink reverse proxy | `deploy/uplink/linkup-uplink.conf:95-109, 132, 180` | `/loc/*` has `access_log off;` (`:132`), but `/crowd` inherits global `access_log /var/log/nginx/linkup-uplink.access.log;` (`:180`) | Logs client IP + timestamp on `POST /crowd`, pairing IP with P1's stable `install_pubkey`. **See P6.** |

### A.3 Ranked Privacy Findings

| ID | Severity | Finding | Exact `file:line` | Status / Tracking |
|---|---|---|---|---|
| **P1** | **HIGH** | **Cross-flow Ed25519 key linkage (Android + iOS):** Both platforms sign `POST /crowd` (`install_pubkey`) and `LOW-6` issue reports (`lat_e6/lon_e6`) with the exact same non-rotating anonymous report Ed25519 seed. The server can join per-minute zone presence directly to exact-GPS reports. | Android: `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt:472`, `ble/AnonymousReportKeyStore.kt:21, 42`, `uplink/HttpUplinkService.kt:46`. iOS: `ios/LinkUp/AppState.swift:2347, 2450, 2474`, `Protocol/AnonymousReportKey.swift:40-59`. | Filed as **`4087ee3d`** (`PRIV-KEYLINK`, currently HOLD pending heatmap decision `#8923`). Fix: derive/store distinct per-flow keys (and rotate crowd key). |
| **P2** | **HIGH** | **iOS plaintext GPS report trail in `UserDefaults`:** `AppState.applyIssueReportEvent` persists raw encoded `REPORT` frames (exact `lat_e6`/`lon_e6` GPS) for **both own and relayed/received reports**, up to 1024 entries (`maxStoredIssueReportFrames = 1024`), in plaintext `UserDefaults` (`linkup.issueReportFrames.v1`) until `expires_at + 600 s`. Android keeps `ReportStore` RAM-only (`LinkUpBleService.kt:220`). | `ios/LinkUp/AppState.swift:537, 588, 2566-2601`. | Filed as **`8a56d26a`** (`PRIV-IOS-REPORTSTORE`, Mac lane `#8923`). Fix: match Android RAM-only `ReportStore` (or strip coords / cap & encrypt). |
| **P3** | **HIGH** | **iOS `LOG-v1` (`EventLogger.swift`) lacks Release debug gate + AUDIT-X blind spot:** `EventLogger.swift` has zero `#if DEBUG` and zero `enabled` flag; `AppState.swift:696, 752, 762` wires it unconditionally, writing a 5 MB ring (`Documents/linkup-events.jsonl`) with full 16-hex `dev` (`user_id`) and peer IDs. Android fails closed (`LogV1.kt:210`, `LinkUpBleService.kt:532-536`). Moreover, `tools/release_leak_sweep.py` has `rule_a3_android_logv1` (`:235`) for Android but **no equivalent iOS `EventLogger` rule**, allowing P3 to pass AUDIT-X silently. *(Source-verified; no local Xcode Release build on Windows.)* | `ios/LinkUp/Logging/EventLogger.swift:67, 172-187`, `ios/LinkUp/AppState.swift:696, 752, 762`, `tools/release_leak_sweep.py:235, 417-496`. | Filed as **`d6af958b`** (`PRIV-IOS-LOGV1`, Mac lane `#8923`). Also extend `tools/release_leak_sweep.py` with an iOS `rule_i5_ios_logv1` check. |
| **P4** | **HIGH** | **Android private keys in plaintext `SharedPreferences`:** Ed25519 seed, X25519 private key, and anonymous report seed are stored as plaintext hex in `MODE_PRIVATE` `SharedPreferences` (vs iOS Keychain `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). `allowBackup="false"` (`AndroidManifest.xml:52`) blocks ADB/cloud backup, but rooted/debuggable devices read keys directly. | `android/app/src/main/java/org/linkup/app/ble/LocalIdentityStore.kt:18, 101-127`, `ble/AnonymousReportKeyStore.kt:36`. | **Unfiled** — recommend `PRIV-ANDROID-KEYSTORE` (wrap keys with Android Keystore AES-GCM or `EncryptedSharedPreferences`). |
| **P5** | **MED** | **Android Release UI log ring emits peer IDs, display names, and pairing SAS:** `appendLog` (`LinkUpBleService.kt:2840-2846`) is NOT debug-gated (only the logcat sink at `:2926-2933` is); `formatServiceInitLog` (`:2941-2950`) also writes 8-hex own `user_id` into the 120-line RAM ring in Release. | `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt:648, 977, 980, 995, 1031, 1036, 1044, 1049, 2840-2846, 2941-2950`. | **Unfiled** — recommend `PRIV-ANDROID-UILOG` (gate `appendLog` or scrub SAS/names/peer IDs in Release; note `#8923`/`#8932` split this from `d6af958b`). |
| **P6** | **MED** | **Nginx `access_log` active on `/crowd`:** `/loc/*` explicitly sets `access_log off;` (`:132`), but `/crowd` (`:95-109`) inherits global `access_log` (`:180`), logging source IP + timestamp alongside P1's `install_pubkey`. | `deploy/uplink/linkup-uplink.conf:95-109, 132, 180`. | **Unfiled** — recommend `PRIV-NGINX-CROWD-LOG` (add `access_log off;` to `/crowd` if heatmap stays). |

*(Secondary observation: chat history `messages/history_v1.dat` on Android `ConversationHistoryStore.kt:568` and iOS `ConversationHistoryStore.swift:33-37` has no retention cap/TTL pruning; consider a bounded retention policy in a future hygiene pass.)*

---

## Part B — Test-Quality Audit (Tests That Cannot Fail / Silent Skips)

### B.1 Patterns Verified Clean

| Pattern Scanned | Scope | Result |
|---|---|---|
| `@Ignore` / `@Disabled` / `.skip(` / `todo: true` in unit suites | Android `src/test`, iOS `LinkUpTests`, `core/`, `tools/` | **0** hits (`conformance.test.mjs` `t.skip(...)` calls at `:1088, 1899, 1944, 1957, 1984, 2021, 2381, 2829` are explicit spec-deviation / absent-server markers documented in `ORGANIZER-PLATFORM-CONFORMANCE.md`). |
| `assertTrue(true)` / `assertEquals(x, x)` / empty `catch {}` | Android, iOS, core/tools JS | **0** hits. |
| `XCTestExpectation` without `wait(for:)` | `ios/LinkUpTests` (`CloudBackendTests.swift`, `OutboundAsymmetryTests.swift`) | **0** unwaited expectations (every `expectation(...)` has a matching `wait(for:timeout:)`). |
| Test methods with zero assertions | iOS (58 files), Android (`@Test` without assert) | **0** real gaps (2 Android `@Test` methods without `assert*` both use `@Test(expected = ...)` at `BoundedAppendListTest.kt:58-61`, `IosOverflowAreaTest.kt:72-75`). |
| `|| true` in `.github/workflows/ci.yml` | `ci.yml:46, 59, 172, 173` | Benign (fallback to full CI matrix when `BASE_SHA` / `CHANGED` empty; `git grep` non-match exit 1 in naming guard). |
| Gradle test exclusions | `android/app/build.gradle.kts`, `ci.yml:192` | **0** `--tests` filters or exclusions on CI Android run. |

### B.2 Real Gaps Found & Mutation Proofs

| ID | Severity | File & Line | Defect | Mutation Used & Observed Result | Recommended Fix |
|---|---|---|---|---|---|
| **T1** | **HIGH** | `.github/workflows/ci.yml:74` | **`organizer-web/` omitted from CI `changes` filter:** `fixtures` job runs 6 `organizer-web/*.test.js` suites (`:133`) and `platform_rehearsal.mjs` (`:159`), but the trigger regex at `:74` is `^(docs/|fixtures/|core/|tools/|server/|\.github/workflows/ci\.yml$)`. Any PR touching only `organizer-web/` sets `fixtures=false, android=false, ios=false` and skips **all** CI jobs. | **Executed M3:** Tested `organizer-web/domain.js` against the exact regex from `ci.yml:74` -> **`False`**. A PR breaking `organizer-web/domain.js` runs 0 CI jobs and passes green. | Add `organizer-web/` to the `FIXTURES` regex at `ci.yml:74`. |
| **T2** | **HIGH** | `.github/workflows/ci.yml:240-245` | **iOS CI silently exits 0 if `LinkUpTests` target is absent:** `if xcodebuild -list ... "LinkUpTests" ... else echo "LinkUpTests target is not present" fi` exits 0 if `LinkUpTests` is dropped/renamed in `ios/project.yml` or `xcodebuild -list` fails. | **Static M4:** Remove or rename `LinkUpTests` in `ios/project.yml` -> `else` branch echoes `"LinkUpTests target is not present"` and returns **exit code 0** (green CI with 0 iOS tests run). | Fail the step (`exit 1`) in the `else` branch instead of echoing and succeeding. |
| **T3** | **MED** | `android/app/src/test/java/org/linkup/app/map/MapStyleExpressionsTest.kt:114-116` | **Silent `assumeTrue` skip when `FestivalMapView.kt` is not found:** `locateFestivalMapView()` returns `null` if `FestivalMapView.kt` is renamed/moved or `user.dir` depth changes; `assumeTrue(..., source != null)` silently marks the MAP-LABELS regression guard SKIPPED instead of failing. | **Executed M2 (isolated mirror):** Renamed `FestivalMapView.kt` -> `FestivalMapViewSource.kt` (still defines `class FestivalMapView`, compiles cleanly) and ran `:app:testDebugUnitTest --tests org.linkup.app.map.MapStyleExpressionsTest.allowOverlapIsOnlyEverALiteralInFestivalMapView` -> **`BUILD SUCCESSFUL` (`tests="1" skipped="1" failures="0"`)**. | Replace `assumeTrue(..., source != null)` with `assertNotNull(...)` (matching `ScanRecoveryTriggerWiringTest.kt:32`). |
| **T4** | **MED** | `android/app/src/test/java/org/linkup/app/ble/IosOverflowAreaTest.kt:64-69` | **Tautological assertion:** Line 64 asserts `assertArrayEquals(IosOverflowArea.payloadWithBits(69), f.data)` — calling the exact same `payloadWithBits` function that `scanFilter(69)` uses internally (and line 66 builds `advert` with `payloadWithBits` too). | **Executed M1 (isolated mirror):** Mutated `IosOverflowArea.kt:61` (`payloadWithBits`) to write `0x00.toByte()` instead of setting bit `69` (`0x20`). Ran `:app:testDebugUnitTest --tests org.linkup.app.ble.IosOverflowAreaTest.filterForAMeasuredBitMasksTypeAndThatBitOnly` -> **`BUILD SUCCESSFUL` (`tests="1" failures="0" skipped="0"`)** even though `scanFilter(69).data` has all-zero bitmask bytes! | Pin `f.data` against the golden hex literal `hex("01 00 00 00 00 00 00 00 00 20 00 00 00 00 00 00 00")` (same style as `f.mask` on line 63). |
| **T5** | **MED** | `ios/LinkUpTests/IssueReportTests.swift:467` | **Unguarded `XCTSkipUnless` on bundled fixture:** `try XCTSkipUnless(app.canUseDemoOrganizerTestKey1, "bundled org_keys.json has no test key 1")` silently turns the test into a pass-with-skip if key 1 is removed from the fixture (no tracked task ID, no CI check that skips == 0). | **Static M5:** Remove `key_id: 1` from bundled `org_keys.json` -> `canUseDemoOrganizerTestKey1` becomes `false` -> `XCTSkipUnless` skips the test and XCTest reports **0 failures**. | Inject the test organizer key explicitly in the test (like `AnnouncementsTests.swift`) or `XCTFail` if the required test fixture key is missing. |
| **T6** | **LOW** | `ios/LinkUpTests/IssueReportTests.swift:297-299` | **`try?` silently skips dedup assertion on decode throw:** `if let frame = try? LinkUpFrame.decode(raw) { XCTAssertFalse(fresh.isSeen(msgId: frame.msgId, ...)) }`. If a regression causes `LinkUpFrame.decode` to throw on a frame that was supposed to fail at a higher layer (e.g. `report_wrong_ttl`, `resolve_unknown_key_2`), the `isSeen == false` check is silently skipped. | **Static M6:** Break `LinkUpFrame.decode` to throw on `report_wrong_ttl` while `RelayEngine` still returns `.drop(.ttl)` (or mis-dedups) -> `if let` evaluates `nil`, skipping line 298, and the test stays green. | Use `let frame = try LinkUpFrame.decode(raw)` (unconditional) for vectors that are valid outer frames, or split malformed-frame vectors from valid-envelope drop vectors. |

---

## Recommended Fix Tasks (Not Implemented in This Audit Branch)

1. **Already filed:**
   - `4087ee3d` (`PRIV-KEYLINK`): split crowd uplink key from anonymous report key on **both** Android (`LinkUpBleService.kt:472`) and iOS (`AppState.swift:2347`) (HOLD pending heatmap decision).
   - `8a56d26a` (`PRIV-IOS-REPORTSTORE`): remove plaintext `UserDefaults` persistence of `linkup.issueReportFrames.v1` on iOS (`AppState.swift:588, 2573-2601`).
   - `d6af958b` (`PRIV-IOS-LOGV1`): gate iOS `EventLogger` behind `#if DEBUG` + add `rule_i5_ios_logv1` to `tools/release_leak_sweep.py`.
2. **Recommended new tasks to file:**
   - `PRIV-ANDROID-UILOG` (MED): gate/scrub `LinkUpBleService.appendLog` (`:2840-2846`) & `formatServiceInitLog` (`:2941-2950`) in Release builds so SAS, display names, and 8-hex IDs do not enter the UI log ring.
   - `PRIV-ANDROID-KEYSTORE` (HIGH): encrypt Android `LocalIdentityStore` (`:101-127`) and `AnonymousReportKeyStore` (`:36`) private seeds at rest using Android Keystore.
   - `PRIV-NGINX-CROWD-LOG` (MED): add `access_log off;` to `/crowd` in `deploy/uplink/linkup-uplink.conf:95-109` (if heatmap stays).
   - `CI-TEST-QUALITY-BH5` (HIGH/MED): fix T1 (`ci.yml:74` add `organizer-web/`), T2 (`ci.yml:240-245` fail if `LinkUpTests` absent), T3 (`MapStyleExpressionsTest.kt:116` `assertNotNull`), T4 (`IosOverflowAreaTest.kt:64` hex literal), T5 (`IssueReportTests.swift:467`), T6 (`IssueReportTests.swift:297`).
