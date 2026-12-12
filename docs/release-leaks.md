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
```

Exit code: `0` = every rule PASS (a `SKIP` is not a failure unless `--strict`), `1` = at least one
`FAIL`, `2` = not a LinkUp repo root.

## Rules

| Rule | Fails when |
|---|---|
| `A1 android-src-demo-material` | the RFC 8032 demo organizer seed/public key appears in `android/app/src/main` or `src/release` |
| `A2 android-flavor-pairing` | a `src/debug` file has no `src/release` stub while `src/main` uses its symbols; or the release stub logs / carries demo material |
| `A3 android-logv1-gated` | `LogV1Logger` defaults to `enabled = true`, or a builder in `src/main` omits `enabled = BuildConfig.DEBUG` |
| `A4 android-debug-defaults` | an `isDebug`/`enabled` parameter defaults to `true` in `src/main` |
| `A5 android-assets-clean` | the bundled `assets/org_keys.json` carries organizer keys |
| `A6 android-test-hooks` | a `sendTest*`/`demo*`/`inject*` method in `src/main` embeds a 32-byte seed literal |
| `A7 android-artifact` | a release APK/AAB has demo material in `classes*.dex`, assets, resources or `resources.arsc` |
| `I1 ios-demo-material-outside-debug` | demo material in `ios/LinkUp/**/*.swift` sits outside an `#if DEBUG` branch |
| `I2 ios-test-hooks-gated` | a demo/test-hook declaration is neither `#if DEBUG`-gated nor body-guarded (`#else return false`) |
| `I3 ios-release-config` | `ios/project.yml` passes `-DDEBUG` in a Release configuration, or `Info.plist` defines `DEBUG` |
| `X1 no-demo-identity-literals` | a placeholder peer id (`ffffffffffffffff`, `deadbeefdeadbeef`, …) is hardcoded in production sources (hex alphabets such as `"0123456789abcdef".toCharArray()` are excluded) |

iOS is **static only** on purpose: this host has no Xcode, so the sweep reads the Swift sources and
`project.yml` instead of a built `.app`. That is stated in the output (`I1`–`I3` are source rules) and
is why the sweep stays useful on Linux and in the `fixtures` CI job.

## CI wiring

- `.github/workflows/ci.yml` → `fixtures` job (runs for every change): `python3 tools/release_leak_sweep.py`
  plus `--negative-control`, so a leak on either platform fails the build even when only that platform
  changed.
- `.github/workflows/ci.yml` → `android` job, right after `:app:assembleRelease`:
  `python3 tools/release_leak_sweep.py --strict` — the artifact rule is enforced against the APK that
  was just built.

## Negative control (proof the check has teeth)

`--negative-control` copies the tree to a temp dir, injects three leaks of exactly the classes
AUDIT-1/5 fixed (a demo seed in `src/main`, a demo key constant outside `#if DEBUG`, a `LogV1Logger`
built without the debug gate), runs the sweep on the copy and **requires** it to fail. It exits `0`
only when the sweep reported `FAIL` for every injected leak (and prints `NEGATIVE CONTROL BROKEN`
otherwise), so the check can never silently rot into always-green.

It is not only synthetic: run against the tree **before** AUDIT-1 (`git archive 12c9070^`), the sweep
fails on the real historical leaks — `A1`/`A5` (`org_keys.json` carried the demo public key),
`A3` (LogV1 ungated), `A6` (hardcoded seeds in `sendTestOrganizerAlert`/`sendTestStageUpdate`),
`I1`/`I2` (iOS demo constants outside `#if DEBUG`).

## Adding a rule

Add a `rule_*` function that appends one row to the `Report`
(`rep.add("A9 my-rule", "FAIL"|"PASS"|"SKIP", "evidence")`) and register it in `run_sweep`. Keep the
evidence line specific enough that a reader can act on it without re-running the check.
