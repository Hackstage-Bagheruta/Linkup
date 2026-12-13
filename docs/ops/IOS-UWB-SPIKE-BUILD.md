# IOS-UWB-SPIKE-BUILD — one command on the Mac, then the two-phone log

**Task `fe5914d2` (IOS-UWB-SPIKE-MAC).** Branch `feat/uwb-spike-mac-kit`, off
`feat/ios-uwb-spike-89220f17` @ `08080da`. This document is the Mac half of `docs/ops/IOS-UWB-SPIKE.md`
(what the spike refuses and why, and how the token crosses phone to phone). Nothing here changes the wire,
the Swift sources or the Android lane.

The whole point is that the person with the two iPhones types **one command** and cannot install the wrong
configuration on the wrong phone. The script refuses four things: a Release configuration (every token file
is inside `#if DEBUG`), a missing `DEVELOPMENT_TEAM`, zero connected devices, and installing over the main
build's bundle id `org.linkup.app` unless told to.

---

## 1. The literal Mac sequence

Prerequisites on the Mac, once: Xcode 15+ with the iOS platform installed, `xcodegen` (`brew install xcodegen`),
the iPhone pair trusted (`Trust This Computer?` → Trust) with Developer Mode on (Settings > Privacy & Security >
Developer Mode, needs one restart), and an Apple Developer team id from Xcode > Settings > Accounts.

```bash
# 0) once per checkout
git fetch origin
git checkout feat/uwb-spike-mac-kit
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

Step 2 is the only step that needs Xcode. The script is written to the macOS `/bin/bash` 3.2 subset and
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

| Tape (m) | Samples | Direction? | Distance (raw) | Age (s) | Fits parked RANGE cap (420 B) | Screen says | Verdict |
|---|---|---|---|---|---|---|---|
| 0.5 | | yes / no | | | yes / no | `~0.5 m` / `Close by` / `… direction unknown` | pass / fail |
| 1 | | | | | | | |
| 2 | | | | | | | |
| 3 | | | | | | | |
| 5 | | | | | | | |
| 8 | | | | | | | |
| 12 | | | | | | | |

Column rules, so two people fill it in the same way:

- **Samples** — count of readings taken at that distance; fewer than 10 is an anecdote, not a measurement.
- **Direction?** — `yes` only when an `NINearbyObject.direction` arrived that was finite and ≤ 5 s old
  (`arrowExitSec`). Anything else is `no`, and the screen must then show `direction unknown` with no arrow.
- **Distance (raw)** — the two-decimal number off the debug screen, verbatim, to compare against the tape.
  It is never attendee copy (`UWB-FINDING` §6.6 rule 1).
- **Age (s)** — seconds since the last successful range measurement at the moment of reading.
- **Fits parked RANGE cap (420 B)** — the `Fits the parked RANGE cap (420 B): yes | no — report this` line.
  A `no` is a finding: the 420 B cap is reported, never enforced, and a `no` blocks the parked frame.
- **Verdict** — `fail` if an arrow appeared without a measured direction, if a distance was printed that
  contradicts the tape by more than 0.5 m, or if the token did not fit the cap while an arrow was shown.

## 4. What was verified where

`bash tools/ios/xcodebuild_uwb_spike.sh --dry-run` exits 0 on Linux and prints the five-step plan
(generate → resolve bundle id → build-for-testing → Debug build → devicectl table + install per UDID).
`bash -n tools/ios/xcodebuild_uwb_spike.sh` is clean. The build, the install and the device table need
macOS + two iPhones; they were **not** run here and are proven only by the run above on the Mac.
CI: `.github/workflows/ios-uwb-spike.yml` runs `build-for-testing` on a `macos-14` runner and nothing else —
no device, no deploy, no signing secrets.
