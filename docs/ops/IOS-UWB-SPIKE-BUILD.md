# IOS-UWB-SPIKE-BUILD — one command on the Mac, then the two-phone log

**Task `fe5914d2` (IOS-UWB-SPIKE-MAC).** Branch `feat/uwb-spike-mac-kit`, off
`feat/ios-uwb-spike-89220f17` @ `08080da`. This document is the Mac half of `docs/ops/IOS-UWB-SPIKE.md`
(what the spike refuses and why, and how the token crosses phone to phone). Nothing here changes the wire,
the Swift sources or the Android lane.

The whole point is that the person with the two iPhones types **one command** and cannot install the wrong
configuration on the wrong phone. The script refuses four things: a Release configuration (every token file
is inside `#if DEBUG`), a missing `DEVELOPMENT_TEAM`, zero connected devices, and installing over the main
build's bundle id `org.linkup.app` unless told to.

> **Hand Alex this line and nothing else** (on the Mac, in a checkout of `fix/uwb-spike-mac-helper-args`,
> with both iPhones plugged in, unlocked, trusted and Developer Mode on):
>
> ```bash
> DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/xcodebuild_uwb_spike.sh
> ```
>
> It prints each command before running it, installs on every connected iPhone by UDID, and ends with the
> per-phone sanity check. `--dry-run` first if he wants to see the plan. §4.1 lists what was proven on Linux
> and §4.2 what only his Mac can settle — do not skip §4.2.

---

## 1. The literal Mac sequence

Prerequisites on the Mac, once: Xcode 15+ with the iOS platform installed, `xcodegen` (`brew install xcodegen`),
the iPhone pair trusted (`Trust This Computer?` → Trust) with Developer Mode on (Settings > Privacy & Security >
Developer Mode, needs one restart), and an Apple Developer team id from Xcode > Settings > Accounts.

```bash
# 0) once per checkout
git fetch origin
git checkout fix/uwb-spike-mac-helper-args   # this revision; feat/uwb-spike-mac-kit @ 2630dfd is its parent
git pull --ff-only

# 1) what would happen, nothing touched (also the Linux-safe check)
bash tools/ios/xcodebuild_uwb_spike.sh --dry-run

# 2) the real run: generate, build-for-testing, Debug device build, install on every connected iPhone
DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/xcodebuild_uwb_spike.sh

# 3) if step 2 stopped at exit 3 with "org.linkup.app", the spike would replace the main build.
#    Either give the spike its own identity (the sed the script prints) or, deliberately, replace it:
DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/xcodebuild_uwb_spike.sh --replace-main-build

# 4) install on one phone only
DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/xcodebuild_uwb_spike.sh --udid <UDID>
```

Step 2 is the only step that needs Xcode. Before handing it over, the kit can also be checked on a Linux box:
`bash tools/ios/uwb_spike_mac_kit_selftest.sh` stubs `uname`/`xcodegen`/`xcodebuild`/`xcrun` and drives the
Mac-only logic for real (§4.1). The script is written to the macOS `/bin/bash` 3.2 subset and
parses `devicectl` JSON with `python3` (no `jq` on a stock Mac). `SPIKE_DERIVED_DATA` moves the products if
`ios/DerivedData-spike` is not where you want them.

On **each** phone after the install: Settings > Developer > `iPhone to iPhone UWB spike` must be listed. If it
is missing the phone did not get a Debug build — do not run the log below against it. Two-phone field steps:
`docs/ops/IOS-UWB-SPIKE.md` §4.

## 2. The two UDIDs

Fill this in from the install output (`==> install on <UDID>`), then keep it next to the log so a result can
be attributed to a phone.

| | Phone A (organizer / "me") | Phone B (peer) |
|---|---|---|
| UDID | `<fill in>` | `<fill in>` |
| Model | `<fill in>` | `<fill in>` |
| iOS version | `<fill in>` | `<fill in>` |
| Bundle id installed | `org.linkup.app` or spike id | `org.linkup.app` or spike id |
| Developer row present | yes / no | yes / no |

Both rows must say **yes** before a measurement counts.

## 3. Device log template

One block per run, one row per tape distance. Copy, fill, do not summarise — the raw `Distance (raw)` figure
is the measurement, the `~x.x m` label is what an attendee would see.

```
run: <yyyy-mm-dd hh:mm>   venue: <room>   phones: A=<UDID tail> B=<UDID tail>
carrier: Debug   camera assistance: off   airplane mode: on/off
```

Four marks, exactly as in `docs/ops/UWB-FIELD-TEST.md` §4 and `IOS-UWB-SPIKE.md` §4.1. **One table per phone**,
because `Samples with a direction` is per phone and a shared column is how the decisive number gets lost.

**Phone A (stays put)** — `<UDID tail>`

| Tape distance (measured, m) | Displayed distance: `Distance (raw)` | Direction present? (an arrow is drawn) | `Samples with a direction` | `Age` (s) | Fits the parked RANGE cap (420 B) |
|---|---|---|---|---|---|
| 0.5 | | yes / no | | | yes / no — report this |
| 1 | | yes / no | | | yes / no — report this |
| 3 | | yes / no | | | yes / no — report this |
| 5 | | yes / no | | | yes / no — report this |

**Phone B (walks the marks)** — `<UDID tail>`

| Tape distance (measured, m) | Displayed distance: `Distance (raw)` | Direction present? (an arrow is drawn) | `Samples with a direction` | `Age` (s) | Fits the parked RANGE cap (420 B) |
|---|---|---|---|---|---|
| 0.5 | | yes / no | | | yes / no — report this |
| 1 | | yes / no | | | yes / no — report this |
| 3 | | yes / no | | | yes / no — report this |
| 5 | | yes / no | | | yes / no — report this |

For the optional camera-assisted control pass, print one more copy of both tables and write **CAM** next to
the run header. Never mix the two passes in one table: a camera-assisted angle is not a radio measurement.

Row rules, so two people fill it in the same way. Each rule names the on-screen row it is copied from:

- **Tape distance** — the tape's own number, in metres, measured. Not the nominal mark: if the tape says
  `0.47`, write `0.47`. This column is the reference for the next one and is never filled in from the screen.
- **Displayed distance** — the `Distance (raw)` row, verbatim, two decimals and the `m` (`0.52 m`). This is the
  measurement. The product label next to it (`~3.2 m`, `Close by`, `… direction unknown`) is attendee copy and
  is **not** a distance: do not copy it here (why: `UWB-FINDING` §6.6 rule 1).
- **Direction present?** — `yes` only if an **arrow is drawn on the screen** at the moment you read. Not
  "a `Direction vector` row is non-nil": an arrow is the claim, so the arrow is what is recorded. If the arrow
  is gone but `Age` is still under 5 s, write `no` — that gap is a finding, not a rounding choice.
- **`Samples with a direction`** — that row, verbatim. It is a **counter, so it only ever goes up**: if it
  reads lower than the previous mark, or the run header's count disagrees, the session restarted and the block
  is void. **0 at every mark on both phones is the answer to the spike's question, not a failed test**
  (`IOS-UWB-SPIKE.md` §6 item 1) — write the zero down.
- **`Age` (s)** — that row, verbatim, two decimals and the `s`. If the `Age` row is **missing**, there has been
  no successful range yet: nothing on this screen is a measurement, so restart the session on both phones
  instead of filling the row in.
- **Fits the parked RANGE cap (420 B)** — the screen prints exactly `yes` or `no — report this`. Copy one of
  those two strings. `no` is a finding that blocks the parked `RANGE` frame (`UWB-FINDING` §3.1): report it,
  do not round it away. It does not stop the walk — the token still crosses by QR/typed code.

One narrative line per run, in the header block, is enough for anything the six rows cannot hold (an arrow
that appeared without a direction, a distance off the tape by more than 0.5 m, a session that died). Keep it
out of the tables: a judgement column is where a result gets written the way someone hoped it would go.

## 4. What was verified where

This section is deliberately split. Everything in §4.1 was **executed on a Linux box** with the real
transcript below; everything in §4.2 has **never run anywhere yet** and only the Mac can settle it. A green
Linux check is not evidence about Xcode, signing or a phone.

### 4.1 Ran here (Fedora 45, no Xcode, bash 5.3.15, ShellCheck 0.11.0)

```
$ bash tools/ios/xcodebuild_uwb_spike.sh --dry-run        # exit 0
==> preflight
    configuration: Debug (the #if DEBUG gate is what makes the spike screen exist)
    DEVELOPMENT_TEAM: unset -> a real run stops here with exit 2; every step below shows YOUR_TEAM_ID
    host: Linux (not macOS - only --dry-run is possible here; ...)
    tool: xcodegen -> MISSING here (a real run needs it)   [same for xcodebuild, xcrun]
==> 1/5 xcodegen generate (project.yml -> LinkUp.xcodeproj)
==> 2/5 resolve the app bundle from the build settings (not hardcoded)
==> 3/5 main-build guard (org.linkup.app is the main build's bundle id)
    NOT EVALUATED in this dry run: the bundle id is resolved in step 2, which needs xcodebuild.
==> 4/5 build-for-testing, then the Debug device build
==> 5/5 discover the connected iPhones, then install on each UDID
==> dry run complete: nothing was generated, built or installed
exit 0
```

```
$ shellcheck -s bash tools/ios/xcodebuild_uwb_spike.sh        # ShellCheck 0.11.0
exit 0, no findings
$ shellcheck -s bash tools/ios/uwb_spike_mac_kit_selftest.sh
exit 0, no findings
$ bash -n tools/ios/xcodebuild_uwb_spike.sh && bash -n tools/ios/uwb_spike_mac_kit_selftest.sh
OK
```

```
$ tools/ios/uwb_spike_mac_kit_selftest.sh
PASS  C1 two devices, spike bundle id -> 2 installs, exit 0
PASS  C2 install path resolved from build settings (.../DerivedData-spike/Build/Products/Debug-iphoneos/LinkUp.app)
PASS  C3 one install per UDID (FAKE-UDID-0001, FAKE-UDID-0002)
PASS  C4 org.linkup.app without --replace-main-build -> exit 3, 0 installs
PASS  C4b the guard explains itself (says STOPPING and prints the sed)
PASS  C5 org.linkup.app with --replace-main-build -> 2 installs
PASS  C6 zero devices -> non-zero exit, 0 installs
PASS  C6b zero devices names the likely causes (cable, Trust, Developer Mode)
PASS  C7 --udid restricts to one phone -> 1 install
PASS  C7b --udid installed the phone that was asked for
PASS  C8 --udid of an absent phone -> non-zero exit, 0 installs
PASS  C9 --configuration Release -> exit 2, 0 installs
PASS  C10 one device -> 1 install
13 passed, 0 failed
```

`uwb_spike_mac_kit_selftest.sh` stubs `uname`, `xcodegen`, `xcodebuild` and `xcrun`, so the script's own
Mac-only logic — build-settings resolution, app-target selection, the bundle-id guard, the UDID table,
per-UDID install, one device at a time — runs on Linux for real. It proves the script's structure and its
refusals. It does **not** prove that Xcode accepts these arguments, that signing or provisioning works, or
that `devicectl` installs anything. Those stay in §4.2.

**Why the self-test exists (a defect it caught).** Revision `2630dfd` called its JSON helper as
`python3 uwb_spike_kit.py settings` (two argv entries) while the helper's `main()` required three, so it would
have printed its own `usage:` line and exited 2 on the Mac — the run then died at step 2 with
`could not select the app target from -showBuildSettings -json`, before building anything. `--dry-run` cannot
see that path (it never reaches it off macOS), `bash -n` and shellcheck cannot see it either. Against `2630dfd`
the self-test scores **3 passed, 10 failed**; against this revision **13 passed, 0 failed**. The argv guard is
now explicit and `settings` reads the build settings on stdin, which is what the caller passes.

bash 3.2 compatibility is **written for, not proven**: the script avoids every 4.x feature (no associative
arrays, no `${var,,}`, no `mapfile`, no `[[ -v ]]`, no `&>>`, no `set -E`) and was executed only under bash
5.3.15 here, because this host has no bash 3.2 to run. macOS `/bin/bash` is 3.2.57; if a brew bash shadows it,
the script only gets easier to satisfy. The first Mac run is what confirms it.

### 4.2 Not run anywhere yet — the Mac must confirm these

| To confirm | How | If it fails |
|---|---|---|
| `xcodegen generate` accepts `project.yml` | step 1 of the run | the `.xcodeproj` is missing → install `xcodegen` (`brew install xcodegen`) |
| Xcode accepts the exact `xcodebuild` flags (`-destination 'generic/platform=iOS'`, `-derivedDataPath`, `build-for-testing`, then `build`) | step 4 of the run | copy the failing invocation into the report; the flags are printed before they run |
| Signing/provisioning with your team (`-allowProvisioningUpdates`) | step 4 | Xcode ▸ Settings ▸ Accounts, then re-run with the right `DEVELOPMENT_TEAM` |
| `-showBuildSettings -json` returns `TARGET_BUILD_DIR`/`WRAPPER_NAME` for the app target | step 2 prints both values | if either is empty the run stops there rather than installing the wrong bundle |
| `xcrun devicectl list devices --json-output` prints the table | step 5 | unlock the phone, tap **Trust**, enable Developer Mode, re-run |
| `xcrun devicectl device install app` actually installs, per UDID | step 5, once per phone | first install needs **Settings ▸ General ▸ VPN & Device Management ▸ Developer App ▸ Trust** |
| the installed app shows **Settings ▸ Developer ▸ iPhone to iPhone UWB spike** | on each phone | a missing row means a non-Debug build — do not fill in §3 against it |

CI: `.github/workflows/ios-uwb-spike.yml` runs `xcodegen generate` + `build-for-testing` on a `macos-14`
runner and nothing else — no device, no deploy, no signing secrets. It is the first real compile of these
Swift files that this project can get without hardware; **its run status has not been read from this host**
(there is no GitHub token here), so treat it as unverified until someone opens the run.
