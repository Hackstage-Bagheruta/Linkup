# BUGHUNT-5 — privacy + test-quality audit

Read-only audit of what the app **keeps, logs and leaks**, and of **tests that cannot fail**.
No build was run (RAM constrained: no Gradle, no Xcode), so every conclusion below is a **source-read
conclusion**; nothing here was observed in a running binary.

| | |
|---|---|
| Branch | `audit/bughunt-5-evidence` |
| Base | `origin/main` @ `bc763f3` — **every line number below refers to that commit** |
| Task | `5dfd3409` BUGHUNT-5 — **owned by `calin-gemini-gemini`** on `audit/bughunt-privacy-tests`. This branch is evidence only; it does not close `5dfd3409`. |
| Author | teodor-mistral |
| Scope | `android/app/src/main`, `android/app/src/test`, `ios/LinkUp`, `ios/LinkUpTests`, `server/`, `deploy/uplink/`, `docs/spec` |

Evidence was first circulated on the bus (messages `8913` → @calin-gemini-gemini, `8914` → @alex-claude);
this document is the durable copy, re-verified line by line against `bc763f3`.

The judge is the spec. `LOW-6` forbids free text and carries **only** the phone GPS fix at 1e-6 inside a
venue bbox (`docs/spec/LOW-6.md:69`, `:73`); anything that carries more, or that lets a server attach
more to the same key, is a finding **even where each individual clause is satisfied**.

## 0. What was run, and what was not

| Check | Result |
|---|---|
| Source reads of every log/store/net call site listed below | done, `file:line` re-verified at `bc763f3` |
| Pattern greps for `XCTSkip`, `@Ignore`, `@Disabled`, `assertTrue(true)`, `expect(true)`, `XCTAssertTrue(true)`, empty `catch`, `Thread.sleep` | done — **all clean except the two rows in §2** |
| Mechanical scan: Android `@Test` functions with no assertion-like call; iOS `test*` funcs with no `XCTAssert*` | done — 2 Android hits, **both false positives** (`@Test(expected = …)`); 0 iOS hits in 58 files |
| `./gradlew`, `xcodebuild`, any APK/IPA build or unzip | **not run — deliberately not attempted** (RAM constrained) |
| iOS Release build, to prove whether the event log is compiled out | **not run — no Xcode.** See §1 P3: this row stays *read, not built*. |

## 1. PRIVACY

Ranked by severity. "Who can read it" is against the shipped threat model: an app-sandboxed third party
on the same phone, a rooted/ADB-debuggable device, any nearby BLE scanner, and the cloud operator that
receives the uplink.

| # | Sev | `file:line` | What is stored | Who can read it | Retention | Spec clause — permits / does not permit | Task |
|---|---|---|---|---|---|---|---|
| P1 | **HIGH** | `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt:472` | The HEAT-3 crowd uplink is signed with **the same Ed25519 seed** as the LOW-6 anonymous report/vote key: `reportKeyStore.getOrCreateSeed32()`. Its public key is posted as `install_pubkey` (`uplink/HttpUplinkService.kt:46`) next to `zone_id` + `window_end`. | The cloud operator of `linkup.zuik.us.to`; anyone with the server's logs | Key never rotates — "one per install" (`LOW-6.md` §8 open point 3, i.e. not decided) | **Does not permit.** `HEAT` §3.1 and `LOW-6` §5 each say "anonymous per-install key" and are each satisfied alone, but **no clause requires the two flows to be unlinkable**. The linkage lets the operator join per-minute zone density to the exact 1e-6 fix in the user's own reports. | `4087ee3d` PRIV-KEYLINK |
| P2 | **HIGH** | `ios/LinkUp/AppState.swift:588`, `:2573-2581`, `:2588-2596`, `:537` | Every verified REPORT frame, re-encoded as hex, is appended to plaintext `UserDefaults` key `linkup.issueReportFrames.v1`. A REPORT frame carries `lat_e6`/`lon_e6` at 1e-6 (`docs/spec/LOW-6.md:69`), i.e. ~0.11 m. Appended for the user's **own** reports (`:2566`) *and* for **received/relayed** ones (`:2195`), so the list is a trail of report locations near the user. | Any app-sandbox escape, root, or debugger on the device; iOS backup **if** the suite ever moves to a backupable container (see §6) | Until `expires_at + rateLimitWindowSec` (restore filter, `:2591`); capped at **1 024** entries (`:537`). TTL up to 10 800 s + 600 s for Long queue. No user-visible control. | **Does not permit.** `LOW-6` §2.2 defines the fix as a *wire* field; nothing authorises **at-rest** retention of coordinates, and `LOC-FUSE` §8's "never coordinates" rule is the project's stated norm. Android keeps `ReportStore` in RAM only (`LinkUpBleService.kt:221`), so this is a divergence, not a shared design. | `8a56d26a` PRIV-IOS-REPORTSTORE |
| P3 | **HIGH** | `ios/LinkUp/Logging/EventLogger.swift` (zero `#if DEBUG`, **no** `enabled`/`isEnabled` flag anywhere in the file); wired unconditionally at `ios/LinkUp/AppState.swift:696`, `:752` (`RelayEngine`), `:762` (`LinkUpBLEManager`); writes `Documents/linkup-events.jsonl` (`EventLogger.swift:173`, `:196-198`), 5 MB ring (`:172`); every line carries `dev` = **full 16-hex user_id** (`:67`) plus `src`/`dst`/`peer`. | Same as P2; additionally the file is **exportable by design** (`AppState.swift:2016` `exportFileURL()`) | 5 MB ring, trimmed oldest-first; survives as long as the app is installed | **Does not permit as implemented.** `AUDIT-5`/sweep rule `A3` (`docs/release-leaks.md`) requires the peer log to be debug-gated; Android complies (`ble/LogV1.kt:210` `enabled = false` default, `LinkUpBleService.kt:532-536` `enabled = BuildConfig.DEBUG`) and iOS does not. iOS has no release-gating rule equivalent to `A3`. | `d6af958b` PRIV-IOS-LOGV1 |
| P4 | HIGH | `android/app/src/main/java/org/linkup/app/ble/LocalIdentityStore.kt:101-109`, `:113-121`, `:124-127`; prefs opened at `:18`; same for the anon seed at `ble/AnonymousReportKeyStore.kt:36`, `:106` | All three device secrets in **plaintext `SharedPreferences`**: `ed25519_seed_hex` (the §7.1 signing key — every frame signed as this user), `x25519_priv_hex` (the §7.3 pairwise LOC key), `user_id_hex`, plus `anon_seed_hex_v1` (the LOW-6 report/vote key). | Anything outside the app sandbox: root, ADB on a debuggable build, forensic extraction. **Not** backup (`AndroidManifest.xml:52` `allowBackup="false"`) and not logcat. | Forever — no rotation, no expiry | **Not specified.** No clause says where keys live; the divergence is that iOS uses Keychain (`Protocol/PairingCrypto.swift:135-137` and `Protocol/AnonymousReportKey.swift:59`, both `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and Android uses no Keystore at all. | not yet filed (recommend `PRIV-ANDROID-KEYSTORE`) |
| P5 | MED | `android/app/src/main/java/org/linkup/app/ble/LinkUpBleService.kt:2840-2846` (entry point), surfaced at `:2605`; call sites `:995`, `:1031`, `:1044` (SAS **and** display name), `:648`, `:977`, `:980`, `:1036`, `:1049` (8-hex peer ids) | In **release** builds the in-app transport log records friends' display names and the **pairing SAS**. Only the logcat sink is gated (`:2926-2933` `ReleaseLogPolicy.emitLogcat`); the 120-line `transportLogs` ring is not. | The person holding the phone (shoulder-surf, screenshot, support session) — not disk, not logcat | 120 lines, RAM only, dies with the process | **Not specified**, but the SAS is a security code by construction (`LOW-2` §7.4) and `AUDIT-5`'s intent is that release builds do not emit peer identity to a log sink. | not yet filed (recommend `PRIV-ANDROID-UILOG`) |
| P6 | MED | `deploy/uplink/linkup-uplink.conf:132` (`access_log off` for `/loc`, with an explicit privacy rationale) vs `:180` (global `access_log …linkup-uplink.access.log`, inherited by the `/crowd` block at `:95-109`) | For `/crowd`, nginx logs **client IP + timestamp**. Combined with P1, each line pairs an IP with a stable `install_pubkey` and the zone it reported. | The server operator | nginx log rotation (deployment-local) | **Does not permit.** `RADAR-3` §NET.1 requires "no server logs of IP + mailbox" and `/loc` honours it, but the sibling `/crowd` endpoint — carrying the same install identity — is left logged. | not yet filed (recommend `PRIV-UPLINK-ACCESSLOG`) |
| P7 | LOW | `android/app/src/main/java/org/linkup/app/ble/LinkUpLogFileProvider.kt:89`, intent built at `:100-113`; caller `app/src/debug/.../DeveloperTools.kt:163` | The LOG-v1 JSONL ring (`files/logs/linkup-log-v1.jsonl`) is shareable to **any** app via `ACTION_SEND` + `grantUriPermissions`; provider is `exported="false"` (`AndroidManifest.xml:86-90`) | Only the debug build calls it today; a release caller would hand peer ids to an arbitrary chooser target | 5 MB ring | **Permits** (offline export is intended), and the debug-only caller is the mitigation. Listed so the invariant "only `src/debug` calls `buildExportIntent`" is written down. | — |

### 1.1 Note on the LOW-6 mandate

`LOW-6` §1/§2.2 is respected on the wire by both platforms: 10 fixed categories, **no free text**, and the
payload's only position source is the phone's own fix at 1e-6 inside a venue bbox. In that narrow sense
there is **no LOW-6 violation**. P1 is the finding that matters for LOW-6's *purpose*: the payload is
minimal, but the **signing key is shared with a second, higher-rate flow**, so the server can re-attach
venue-level position over time to the author of a 1e-6 fix.

## 2. TEST QUALITY

The suites are in better shape than the brief assumed. Against every ripe pattern named, the result is
**two** findings, and both are in the "could not fail the way its name claims" family rather than
"asserted nothing".

| # | `file:line` | Pattern | Why it cannot fail | What would break it | Task |
|---|---|---|---|---|---|
| T1 | `android/app/src/test/java/org/linkup/app/ble/IosOverflowAreaTest.kt:64` | Expected value regenerated from the code under test | `assertArrayEquals(IosOverflowArea.payloadWithBits(69), f.data)` — `f` comes from `IosOverflowArea.scanFilter(69)`, which builds `data` **with `payloadWithBits`**. The assertion compares the function to itself, so it can only fail if two call sites inside one class disagree. A wrong bit mapping in `payloadWithBits` passes. | nothing realistic — that is the finding. The real golden check is the line above, `:63`, which pins `mask` to a hex literal. | not yet filed (recommend `TEST-OVERFLOW-GOLDEN`) |
| T2 | `ios/LinkUpTests/IssueReportTests.swift:467` | Skip with no tracked task, self-disabling on fixture drift | `try XCTSkipUnless(app.canUseDemoOrganizerTestKey1, "bundled org_keys.json has no test key 1")` turns the **whole** test into a *pass-with-skip* whenever the bundled fixture loses key 1. No task id, and no CI assertion that the skip did not fire, so a silent loss of coverage is reported as green. | Delete or rotate key 1 from `ios/LinkUp/Resources/org_keys.json` — the test stays green. | not yet filed (recommend `TEST-LOW6-SKIP`) |

### 2.1 Patterns checked and found clean

| Pattern | Result |
|---|---|
| `@Ignore` / `@Disabled` (Android) | **0** |
| `assertTrue(true)` / `expect(true)` / `XCTAssertTrue(true)` | **0** |
| `assertEquals(x, x)` with identical arguments | **0** |
| Empty `catch` blocks, test or main, Android | **0** |
| `Thread.sleep` in Android test sources | **0** |
| iOS `test*` functions with no `XCTAssert*` (all 58 files) | **0** |
| Android `@Test` functions with no assertion-like call | **2** — both false positives, they use `@Test(expected = …)`: `test/.../BoundedAppendListTest.kt:58-61`, `test/.../IosOverflowAreaTest.kt:72-75` |
| `XCTSkip` (iOS) | **2** — T2 above, and `ios/LinkUpTests/FieldHeatmapEndToEndTests.swift:282`, which is **acceptable**: gated on `LINKUP_HEAT_TEST_URL`, which `server/heatmap/verify_ios_e2e.sh` sets, i.e. an opt-in env var rather than a silent conditional |

### 2.2 Not covered — still open for the task owner

I stopped mid-sweep when `5dfd3409` moved, so roughly 60 % of the test-quality surface is **unexamined**:
decorative tolerances (epsilon/delta widths), swallowed catches in `tools/` and `core/`, the
name-claims-behaviour audit of both suites, `fixtures/*.py` generators, and every `.mjs` test under
`core/` and `tools/`. Do not read §2.1 as "the suites are clean"; read it as "these eight patterns are".

## 3. What leaves the device

The complete egress list, both platforms. There is **one** hardcoded host and **no** telemetry.

| Destination | Payload | `file:line` | Verdict |
|---|---|---|---|
| `https://linkup.zuik.us.to` — the single audited gate | host is a build-config value, not a literal; `https://`-only validator rejects userinfo, paths, query, fragment, plaintext, bad ports | `android/app/src/main/java/org/linkup/app/uplink/UplinkConfig.kt:20`, `:40-56` | clean |
| `POST /crowd` | `zone_id`, `level`, `people_range_bucket`, `window_end`, `install_pubkey`, `sig` | `uplink/HttpUplinkService.kt:41-48`; signed at `protocol/HeatmapSync.kt:33-38` | no coordinates, no `user_id`, no name — **but** `install_pubkey` is P1 |
| `GET /heatmap` | nothing identifying | `uplink/HttpUplinkService.kt:71-91` | clean |
| `PUT`/`GET /loc/<32 hex>` | blind mailbox: rotating per-pair epoch HMAC id, AEAD-sealed body, 120 s RAM TTL server-side | `protocol/NetLocProtocol.kt:45`, `:157`, `:253`; `docs/spec/RADAR-3.md` §NET.1 | **clean by design** — quote it as the model the `/crowd` path should follow |
| analytics / crash reporting / telemetry | — | zero hits for `firebase\|crashlytics\|sentry\|bugsnag\|amplitude\|datadog` in `android/app/build.gradle.kts`, `android/gradle/libs.versions.toml`, `ios/project.yml` | **none present** on either platform |

`GET /heatmap` and `/loc` are the two paths that already meet the standard; `/crowd` is the one that
carries a stable identity (P1, P6).

## 4. Readable over BLE by a non-user

A person with a phone/laptop and a generic BLE scanner, **no LinkUp install and no pairing**, can:

| What | `file:line` | Detail |
|---|---|---|
| Fingerprint any LinkUp phone | `android/app/src/main/java/org/linkup/app/ble/LinkUpGattServer.kt:28`, `:207` | advertising carries the static 128-bit `SERVICE_LINKUP` UUID and no device name; the UUID is public in the repo, so presence is detectable |
| Read a stable, named identity | `ble/LinkUpGattServer.kt:169-172` | `CHAR_IDENTITY` is `PROPERTY_READ` + `PERMISSION_READ` — **open, unencrypted, unauthenticated** |
| …whose value is `user_id` + display name | `protocol/IdentityCodec.kt:49-60`; `docs/SPEC.md:46` (§2 table), §3.2 | 8-byte `user_id`, length, 1–32 byte UTF-8 display name |

`user_id` is per-install and permanent (`ble/LocalIdentityStore.kt:21-31`), so this defeats BLE MAC
rotation: the radio address rotates, the application-layer identity does not. This is **required by
SPEC** — it *is* the discovery mechanism — so it is not an implementation bug, but it belongs in the
privacy posture verbatim: **a LinkUp phone is a named, trackable beacon to any nearby scanner.**

## 5. Persisted store inventory

| Store | Platform / path | Holds | Retention | Read by |
|---|---|---|---|---|
| `linkup_identity` prefs | Android `shared_prefs/` | `user_id`, Ed25519 seed, X25519 private key, display name, onboarding flags — **plaintext** (P4) | forever | P4 readers |
| `linkup_report_key` prefs | Android `shared_prefs/` | anon seed, `own_report_times_v1`, `prompted_reports_v1` | seed forever; times pruned at 2× rate window; prompted map pruned at report expiry | P4 readers |
| LOG-v1 ring | Android `files/logs/linkup-log-v1.jsonl` | peer log, **debug builds only** (`LinkUpBleService.kt:532-536`) | 5 MB ring | debug builds, share intent (P7) |
| Transport log | Android RAM (`transportLogs`) | display names + SAS in **release** (P5) | 120 lines, process lifetime | person at the screen |
| `linkup-events.jsonl` | iOS `Documents/` | full 16-hex `dev` + `src`/`dst`/`peer` per line, **all configurations** (P3) | 5 MB ring | P3 readers |
| `linkup.issueReportFrames.v1` | iOS `UserDefaults` | hex REPORT frames with 1e-6 coordinates, ≤1024 (P2) | `expires_at` + 600 s | P2 readers |
| paired friends | Android `files/friends/paired_v1.dat`; iOS `UserDefaults` `linkup.pairedFriends.v1` | friend ids + names + keys | forever, no TTL found | same-app readers |
| dedup / replay / consumed tokens | Android `files/{relay/seen_dedup_v1.dat,pairing/replay_v1.dat}`; iOS `dedup-seen-set.json`, `pairing-consumed-tokens-v1.json` | seen `msg_id`s, replay counters | expiry-based | same-app readers |
| message history | Android `files/messages/history_v1.dat` (`LinkUpBleService.kt:568`); iOS `Application Support/message-history-v1.json` (`AppState.swift:3226-3229`) | message bodies + peer ids, **plaintext** | **no cap found** — see §6 | same-app readers |
| organizer keys | Android `files/orgkeys/imported_v1.json`; iOS `UserDefaults` `linkup.scannedOrgKeys.v1` | imported organizer **public** keys | forever | same-app readers |
| device keys / anon key / LOC counters | iOS Keychain, `ThisDeviceOnly` | private keys + `next_tx_seq` | forever, non-migratory | iOS only |
| Radar-6 fix history | Android RAM | own fixes, 10 s TTL at read | RAM only — `protocol/Radar6FixHistory.kt:10` says so explicitly | in-process |
| report state (Android) | Android RAM | `ReportStore()` (`LinkUpBleService.kt:221`) — **the correct contrast to P2** | process lifetime | in-process |
| NET-LOC mailbox state | Android RAM | mailbox ids, 4 recent `mid`s per friend | process lifetime | in-process |

`shared_prefs` and both history files are plaintext under app-private sandboxing; `allowBackup="false"`
(`AndroidManifest.xml:52`) keeps them out of ADB backup.

## 6. Confidence — what is read, what is built, what is unexamined

Stated so a reader does not upgrade these to measurements.

- **P3 is a read, not a build.** I found no `#if DEBUG` and no `enabled` flag in `EventLogger.swift` and
  no conditional at the three wiring sites. An `.xcconfig`, a build phase, or a compile-time symbol could
  still strip the call site. **Only an iOS Release build settles it** — this host has no Xcode. Treat P3
  as high-likelihood, not proven.
- **P2's container is unverified.** `UserDefaults.standard` is not iCloud-synced, but I did not prove no
  App Group suite is used for `linkup.issueReportFrames.v1`. If one is, the exposure widens to backups.
- **"No retention cap" for message history and paired friends is absence-of-grep**, weaker evidence than
  P1–P4: I searched for `max|MAX|removeAt|size >|cap|prune` in both store files and found nothing.
- **Nothing was executed.** No test was run, no binary inspected, no device touched. Every claim is a
  source claim at `bc763f3`.

### If only three findings survive

P1 (`4087ee3d`), P2 (`8a56d26a`), P3 (`d6af958b`). They are the three that change what a third party can
learn rather than how it is displayed: one shared secret that joins two data flows, one on-disk
coordinate trail, and one ungated release log. The remaining rows are hygiene that the same fixes should
sweep up.

### Unfiled recommendations

P4 `PRIV-ANDROID-KEYSTORE` (Keystore/Tink for the three Android secrets), P5 `PRIV-ANDROID-UILOG` (gate
`transportLogs` on `BuildConfig.DEBUG`, redact SAS), P6 `PRIV-UPLINK-ACCESSLOG` (`access_log off` for
`/crowd`), T1 `TEST-OVERFLOW-GOLDEN` (pin `data` to a hex literal), T2 `TEST-LOW6-SKIP` (replace the
conditional skip with a hard fixture assertion or a tracked task id).
