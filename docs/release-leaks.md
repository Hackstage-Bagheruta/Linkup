# Release-leak sweep (AUDIT-X)

AUDIT-1..7 each closed **one** leak (demo organizer key, release logcat, LogV1 peer log, developer
hooks, …). This sweep is the single check that keeps the whole **class** closed: it fails when demo
key material, the LogV1 peer log, test hooks or debug-only flags reach release code or a release
artifact, on both platforms.

```
python3 tools/release_leak_sweep.py              # source + any release APK/AAB found in the tree
python3 tools/release_leak_sweep.py --apk app-release-unsigned.apk
python3 tools/release_leak_sweep.py --strict      # a missing release artifact is a FAIL (CI, android job)
python3 tools/release_leak_sweep.py --negative-control   # self-test: injected leaks MUST fail the sweep
python3 tools/release_leak_sweep.py --artifact-negative-control app-debug.apk   # A7 MUST fail on a dirty APK
python3 -m unittest tools/test_release_leak_sweep.py    # the same, offline and in CI
```

Exit code: `0` = every rule PASS (a `SKIP` is not a failure unless `--strict`), `1` = at least one
`FAIL`, `2` = not a LinkUp repo root.

## Rules

| Rule | Fails when |
|---|---|
| `A1 android-src-demo-material` | the RFC 8032 demo organizer seed/public key appears in `android/app/src/main` or `src/release` |
| `A2 android-flavor-pairing` | a `src/debug` file has no `src/release` stub while `src/main` **really references** one of its types — package-qualified, imported, or unqualified and unresolvable in `src/main` — or the release stub logs / carries demo material. A bare simple name that `src/main` resolves to its own nested type (e.g. `HeatGrid.DecodeResult` vs a spike's `SpikeDecodeResult.DecodeResult`) is a name collision, not a reference, and does not fail |
| `A3 android-logv1-gated` | `LogV1Logger` defaults to `enabled = true`, or a builder in `src/main` omits `enabled = BuildConfig.DEBUG` |
| `A4 android-debug-defaults` | an `isDebug`/`enabled` parameter defaults to `true` in `src/main` |
| `A5 android-assets-clean` | the bundled `android/app/src/main/assets/org_keys.json` carries organizer keys |
| `A6 android-test-hooks` | a `sendTest*`/`demo*`/`inject*` method in `src/main` embeds a 32-byte seed literal |
| `A7 android-artifact` | a release APK/AAB has demo material in `classes*.dex`, assets, resources or `resources.arsc`, **or** carries a `src/debug` hook symbol (`setDemoBlockedPeer`, `sendTestOrganizerAlert`, `sendTestStageUpdate`, `MapDebugActivity`, `Gate 2 Event Log`, `Reset Passive HLL Counter`, `Obstacle filter`) in the dex string pool |
| `I1 ios-demo-material-outside-debug` | demo material in `ios/LinkUp/**/*.swift` sits outside an `#if DEBUG` branch |
| `I2 ios-test-hooks-gated` | a demo/test-hook declaration is neither `#if DEBUG`-gated nor body-guarded (`#else return false`) |
| `I3 ios-release-config` | `ios/project.yml` passes `-DDEBUG` in a Release configuration, or `Info.plist` defines `DEBUG` |
| `I4 ios-assets-clean` | `ios/LinkUp/Resources/org_keys.json` carries organizer keys — iOS has ONE Resources folder shared by Debug and Release, so unlike Android (`src/debug/assets`) whatever it holds ships to the App Store |
| `X1 no-demo-identity-literals` | a placeholder peer id (`ffffffffffffffff`, `deadbeefdeadbeef`, …) is hardcoded in production sources (hex alphabets such as `"0123456789abcdef".toCharArray()` and Swift lines inside `#if DEBUG` — e.g. the RADAR-6b UI-test fixture in `AppState.swift` — are excluded) |

## What is proven here and what a Mac must still prove

This host has **no Xcode**, so the iOS half is static by construction. The split is deliberate and
stated in the output; nothing below pretends to be artifact-level on iOS:

| Check | Proven on Linux/CI | Needs a Mac |
|---|---|---|
| Android release **artifact** content (`A7`) | yes — the APK/AAB is unzipped and scanned byte-wise | — |
| Android **source** gating (`A1`–`A6`) | yes | — |
| Intel: `LogV1Logger` cannot be built enabled in release (`A3`/`A4` + `Audit5ReleaseVariantLogPrivacyTest`) | yes — source rule + the `testRelease` JVM suite in the same android job | — |
| iOS **source** gating + release config (`I1`–`I4`) | yes | — |
| iOS `.app`/`.ipa` content (no demo constant in the compiled binary, resource bundle clean) | no | **yes** — build with `xcodegen && xcodebuild -configuration Release`, then grep the binary for `9d61b19d…`/`d75a9801…`; `I1`–`I4` make that unlikely but they are not a substitute |
| iOS Release `DEBUG` symbol really absent from the built target (`I3` reads `project.yml` only) | no | **yes** — `xcodebuild -showBuildSettings -configuration Release \| grep SWIFT_ACTIVE_COMPILATION_CONDITIONS` |
| Signed-artifact identity (a release build signed with the Android debug keystore, or an iOS ad-hoc/dev profile) | no — CI builds `app-release-unsigned.apk` on purpose | **yes** — check the signing cert on the shipped APK/IPA |
| Resource shrinker behaviour (R8 is **off** in this app, so dex names survive verbatim; if minify is ever enabled the `A7` string checks need a mapping-file equivalent) | n/a today | re-verify if `isMinifyEnabled` is turned on |

## CI wiring

- `.github/workflows/ci.yml` → `fixtures` job (runs for any `tools/`, `docs/`, `fixtures/`, `core/`
  or workflow change): `python3 -m unittest … tools/test_release_leak_sweep.py`, then
  `python3 tools/release_leak_sweep.py` and `--negative-control`, so a leak on either platform fails
  the build even when only that platform changed.
- `.github/workflows/ci.yml` → `android` job, right after
  `:app:testDebugUnitTest :app:testReleaseUnitTest :app:assembleDebug :app:assembleRelease`:
  `python3 tools/release_leak_sweep.py --strict` (artifact rule enforced against the APK that was
  just built) **and** `--artifact-negative-control android/app/build/outputs/apk/debug/app-debug.apk`
  (the debug APK is genuinely dirty, so the scan must go red on it).
- Cost: no new job, no new runner, ~2 s of Python in `fixtures` and ~0.5 s in `android`; the release
  build was already part of the android job, so nothing heavy was added.

## Negative control (proof the check has teeth)

Two independent controls, because a green sweep is only worth something if it can be shown to fail:

1. **Source control** — `--negative-control` copies the tree to a temp dir, injects five leaks of
   exactly the classes AUDIT-1/5 fixed plus the iOS asset class (a demo seed in `src/main`, a demo
   key constant outside `#if DEBUG`, a `LogV1Logger` built without the debug gate, a demo organizer
   key in `ios/LinkUp/Resources/org_keys.json`, a placeholder peer id outside `#if DEBUG`), runs the
   sweep on the copy and **requires** `FAIL` for every injected rule. It exits `0` only then (and
   prints `NEGATIVE CONTROL BROKEN` otherwise), so the check cannot silently rot into always-green.
2. **Artifact control** — `--artifact-negative-control <apk>` runs the A7 scan on an artifact that is
   known to be dirty and requires it to report hits. The **debug APK** is the natural dirty artifact:
   same `src/main`, plus `src/debug`. CI runs it on every android job. `tools/test_release_leak_sweep.py`
   additionally synthesises clean and dirty APKs (demo seed in a dex, demo public key in
   `resources.arsc`, a `setDemoBlockedPeer` symbol, a non-empty `org_keys.json`) so the artifact rule
   is covered even on a host without Gradle.

It is not only synthetic: run against the tree **before** AUDIT-1 (`git archive 12c9070^`), the sweep
fails on the real historical leaks — `A1`/`A5` (`org_keys.json` carried the demo public key),
`A3` (LogV1 ungated), `A6` (hardcoded seeds in `sendTestOrganizerAlert`/`sendTestStageUpdate`),
`I1`/`I2` (iOS demo constants outside `#if DEBUG`). Run against `main` before this branch, it fails
`A3`/`A4` on the `LogV1Logger(enabled = true)` default — that default is now `false` (fail closed),
which is the one source change this branch makes.

## Other leak classes swept while writing this (AUDIT-X deliverable 4)

Findings, checked by hand on this branch's base (`3a5eaeb`). None of them are demo-key leaks; two
need follow-ups and are **not** silently fixed here.

| Class | Result |
|---|---|
| Committed secrets (Google API keys, `BEGIN … PRIVATE KEY`, `bs_…` bus tokens, `sk-…`, `.pem/.key/.p12/.env`) | **clean** — none anywhere in the repo |
| Hardcoded demo/local endpoints in app sources (`10.0.2.2`, `localhost`, `192.168.*`, `127.0.0.1`) | **clean** in Android `src/main`; iOS only rejects loopback base URLs in a helper (`CloudBackend.swift:45`), and the Release base URL is `https://linkup.zuik.us.to` from `ios/project.yml:16` |
| Cloud origin must be https | **enforced** — `android/app/build.gradle.kts:40` `require(uplinkBaseUrl.startsWith("https://"))` at configure time |
| Debug flags defaulting wrongly | **fixed here** — `LogV1Logger(enabled = true)` → `false` (fail closed); `A4` now guards the class |
| Demo assets in a **main** source set | **clean** — `src/main/assets` holds only an empty `org_keys.json` + `widget-seed.json` (offline widget fallback, intentionally shipped); the demo organizer key lives in `src/debug/assets` and in `#if DEBUG` Swift constants |
| Test libraries reachable from app code | **clean** — no `org.junit`/`robolectric`/`mockk`/`androidx.test` import under `android/app/src/main` or `ios/LinkUp` |
| Hardcoded test identities | **clean** — `X1` (placeholder peer ids) green; the only fixtures are inside `#if DEBUG`/test sources |
| iOS Info.plist release hazards | no committed `Info.plist` (xcodegen generates it); `project.yml` sets only usage-description strings, no ATS exception, no `get-task-allow` |
| Android manifest release hazards | `android:allowBackup="false"`; no `debuggable`, no `usesCleartextTraffic`, no custom network-security-config |
| RFC 8032 demo **signing seed** in non-app code | **deliberate, documented** — `server/heatmap/server.mjs:39-41` calls it "Public Demo Organizer Test Key #1 seed … a demo key, not a secret", honors `HEAT_SIGNING_SEED_HEX` (`:250`), refuses a seed that does not match `org_keys.json` (`:264-266`) and logs an explicit warning when the demo key is in use (`:268-269`); `core/heatmap/gen_heatmap.mjs:37` uses it only to generate vectors. Release apps ship an empty `org_keys.json` (`A5`/`I4`), so a demo-signed frame is not trusted on a release phone. No task filed; the only residual risk is running the hosted instance for a real event without setting `HEAT_SIGNING_SEED_HEX` |
| Release signing identity | not checked (CI builds `app-release-unsigned.apk`); listed above as a Mac/human check |

## Adding a rule

Add a `rule_*` function that appends one row to the `Report`
(`rep.add("A9 my-rule", "FAIL"|"PASS"|"SKIP", "evidence")`) and register it in `run_sweep`. Keep the
evidence line specific enough that a reader can act on it without re-running the check. Add a dirty
case to `NEGATIVE_CONTROL_INJECTIONS` (or a synthesised artifact in the unittest) in the same commit —
a rule without a control is not a rule.
