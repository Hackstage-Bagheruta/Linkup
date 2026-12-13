# IOS-UWB-SPIKE-BUILD — one command on the Mac, then the two-phone log

**Task `fe5914d2` (IOS-UWB-SPIKE-MAC).** Branch `feat/uwb-spike-mac-kit`, off
`feat/ios-uwb-spike-89220f17` @ `08080da`. This document is the Mac half of `docs/ops/IOS-UWB-SPIKE.md`
(what the spike refuses and why, and how the token crosses phone to phone). Nothing here changes the wire,
the Swift sources or the Android lane.

The whole point is that the person with the two iPhones types **one command** and cannot install the wrong
configuration on the wrong phone. The script refuses four things: a Release configuration (every token file
is inside `#if DEBUG`), a missing `DEVELOPMENT_TEAM`, zero connected devices, and installing over the main
build's bundle id `org.linkup.app` unless told to.

> **Hand Alex this line and nothing else** (on the Mac, in a checkout of `tools/uwb-field-install` — or of
> any branch that contains `tools/ios/uwb_field_install.sh` — with every iPhone plugged in, unlocked,
> trusted and Developer Mode on):
>
> ```bash
> DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/uwb_field_install.sh
> ```
>
> It builds the **field build** (`origin/main` + `feat/uwb-spike-now`, merged into a throwaway local branch
> that is deleted afterwards), installs on every connected iPhone with one line per UDID, restores his
> checkout, and ends with the Settings ▸ Developer confirmation. It never pushes. `--dry-run` first if he
> wants to see the plan. §5 is the wrapper: §5.1 the command and its output, §5.2 what only his Mac can
> settle, §5.4 the one branch that does **not** merge today (`--with-field-sheet`).
>
> Already on a single spike branch and just want the kit? `DEVELOPMENT_TEAM=ABCDE12345 bash
> tools/ios/xcodebuild_uwb_spike.sh` (§1–§4) is still the entry point for that; the wrapper calls it.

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

---

## 5. The field build: ONE command for every connected iPhone

**Branch `tools/uwb-field-install`.** New file `tools/ios/uwb_field_install.sh`, with its own self-test
`tools/ios/uwb_field_install_selftest.sh`. It wraps §1 rather than replacing it.

The field build is not a branch anybody can check out — it is `origin/main` + `origin/feat/uwb-spike-now`
(`a53d60c`, `4d36a1a`) — so the wrapper merges them into a **throwaway local branch**
(`uwb-field-install/<utc-timestamp>-<pid>`), hands that tree to `tools/ios/xcodebuild_uwb_spike.sh` (the Mac
kit: Debug build, main-build guard, one install per UDID), and puts the checkout back. Three refs merged by
hand next to two plugged-in phones is how a phone ends up with a build nobody can name.

What it refuses, and why:

| Refused | Why it matters | Exit |
|---|---|---|
| a **dirty tree** (tracked edits) | a local edit merged into the integration branch makes the phone build unreproducible; untracked files (`ios/DerivedData-spike/`) are fine and only reported | 2 |
| an **untrusted / locked / Developer-Mode-off** phone, checked **before** the build | a lock screen makes `devicectl` fail; finding that out after a multi-minute build (or in the room) is the failure mode this removes. The stop names the UDID, the reason, and the fix | 4 |
| **zero** connected iPhones | an "installed 0 apps" exit looks like a green run | 4 |
| a **merge conflict** | it aborts the merge, deletes the throwaway branch, restores the checkout and names the unmerged paths. A half-merged tree must never be the thing that gets built, and this script will not resolve a Swift conflict for you | 3 |
| a **non-Debug** configuration | not offered at all; the kit refuses it too | 2 |
| **ever pushing** | there is no `git push` in the script, it never writes to `main` (it branches off `origin/main`), and the self-test fails if a push is ever added — it logs every `git` invocation and diffs the remote's refs | — |

### 5.1 The command

```bash
git fetch origin                                        # once per checkout
DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/uwb_field_install.sh        # THE command
```

Options, all optional:

```bash
bash tools/ios/uwb_field_install.sh --dry-run           # whole plan, nothing touched (Linux-safe)
bash tools/ios/uwb_field_install.sh --team ABCDE12345   # same as DEVELOPMENT_TEAM=
bash tools/ios/uwb_field_install.sh --udid <UDID>       # one phone only (repeatable)
bash tools/ios/uwb_field_install.sh --no-build          # reuse ios/DerivedData-spike, only install
bash tools/ios/uwb_field_install.sh --with-field-sheet  # + ffb98fa: one-tap sheet + uwb_sample (§5.4)
```

Exit codes: `0` ok · `2` preflight/usage refusal · `3` merge conflict (nothing built, checkout restored) ·
`4` device problem (none connected, untrusted, locked, Developer Mode off) · `1` build/install failure from
the kit (the checkout is still restored).

**Output you should see.** This is the `--dry-run` transcript from this host (Fedora, no Xcode, so
`--dry-run` is the only mode that runs here), verbatim except that the absolute paths are shortened to
`<repo>`:

```
==> 1/5 preflight
    host: Linux (not macOS - only --dry-run is possible here; every real step below is printed, not run)
    repo: <repo>
    configuration: Debug (the #if DEBUG gate is what makes the spike screen exist)
    DEVELOPMENT_TEAM: unset -> a real run stops here with exit 2; the plan below shows YOUR_TEAM_ID
    tool: xcodegen -> MISSING here (a real run needs it)
    tool: xcodebuild -> MISSING here (a real run needs it)
    tool: xcrun -> MISSING here (a real run needs it)
    tool: python3 -> /usr/bin/python3
    start: tools/uwb-field-install @ 44b1d1e

==> 2/5 devices: is every phone we are about to install on actually ready?
    [dry-run] xcrun is not on PATH on this host, so the device table cannot be read here.
              On the Mac this step runs: xcrun devicectl list devices --json-output <json>,
              then one line per iPhone, and STOPS before the build on an unready phone:
                untrusted   -> unlock, tap Trust on 'Trust This Computer?', re-run
                locked      -> unlock the phone, leave it on the Home screen
                devmode_off -> Settings > Privacy & Security > Developer Mode on, restart

==> 3/5 integration branch: origin/main + feat/uwb-spike-now
    [dry-run] git -C <repo> fetch origin --prune main feat/uwb-spike-now
    [dry-run] git -C <repo> checkout -b uwb-field-install/<utc-timestamp>-<pid> origin/main
    [dry-run] git -C <repo> merge --no-ff --no-edit -m uwb-field-install: merge origin/feat/uwb-spike-now origin/feat/uwb-spike-now
    [dry-run] then, after the build: git checkout <your branch> && git branch -D uwb-field-install/<utc-timestamp>-<pid>
    [dry-run] and never git push: that branch is throwaway and must not reach origin

==> 4/5 build: Debug device build through the Mac kit (xcodebuild_uwb_spike.sh)
    kit: <repo>/tools/ios/xcodebuild_uwb_spike.sh
    derived data: <repo>/ios/DerivedData-spike
    $ <repo>/tools/ios/xcodebuild_uwb_spike.sh --dry-run
    ... (the kit's own five-step plan, printed inside the same run)
==> dry run complete: nothing was fetched, merged, built or installed
```

On the **Mac** a real run replaces the `[dry-run]` lines and adds the four blocks below. These are the lines
to look for, one per step; the device table and the `xcodebuild` transcript can only come from his machine
(§5.2).

```
==> 2/5 devices: is every phone we are about to install on actually ready?
    $ xcrun devicectl list devices --json-output /var/folders/.../devices.json
    target 00008110-000A1B2C3D4E5F6G   Phone A   iPhone16,1  iOS 17.4   paired/booted
    target 00008120-0001A2B3C4D5E6F7   Phone B   iPhone15,2  iOS 17.3   paired/booted
    target 00008130-0002A3B4C5D6E7F8   Phone C   iPhone14,3  iOS 17.2   paired/booted
    phones ready: 3

==> 3/5 integration branch: origin/main + feat/uwb-spike-now
    origin/feat/uwb-spike-now -> 4d36a1a (fix(ios): drop the .unknown arm that stops the spike compiling ...)
    integration branch: uwb-field-install/20261213T043757Z-1041955 (67ed1a7)

==> 4/5 build: Debug device build through the Mac kit (xcodebuild_uwb_spike.sh)
    $ ... xcodebuild ... -configuration Debug -destination 'generic/platform=iOS' ... build
    app: /.../ios/DerivedData-spike/Build/Products/Debug-iphoneos/LinkUp.app

==> install on 00008110-000A1B2C3D4E5F6G
==> install on 00008120-0001A2B3C4D5E6F7
==> install on 00008130-0002A3B4C5D6E7F8
==> done: 3 device(s) installed from one build
    On EACH phone now: Settings > Developer > "iPhone to iPhone UWB spike" must be listed.
```

The last block is the point of the whole exercise, so it is repeated here: after the install, **on every
phone**, open **Settings ▸ Developer** and confirm the row **`iPhone to iPhone UWB spike`** exists. If it does
not, that phone got a Release build or the install did not take — do not run the field log against it
(`#if DEBUG` gates every file that can exchange a token; `IOS-UWB-SPIKE.md` §1).

Then fill in §2's UDID table from the `target` lines (one row per phone: the wrapper installs on **all** of
them by default, so three phones means three rows), and run the two-phone steps in `IOS-UWB-SPIKE.md` §4.

**The four tape marks.** The default build is `main + feat/uwb-spike-now`, which prints the six fields but has
**no one-tap sheet** — the wrapper says so in its last lines and you write the rows down (§3's tables).
`--with-field-sheet` adds `ffb98fa`'s sheet, where one tap per mark records and copies them
(`IOS-UWB-SPIKE.md` §4.1): tap **`Record 0.5 m and copy the sheet`**, then `1`, `3`, `5` — four taps, one
paste, and the same rows land in `linkup-events.jsonl` as `uwb_sample` (§4.2). That branch does not merge
into `main` today; see §5.4.

### 5.2 Not verified here — the Mac must confirm these

| To confirm | Why it is not settled on Linux |
|---|---|
| `xcrun devicectl list devices` really emits `connectionProperties.pairingState` and `deviceProperties.developerModeStatus` / `lockState` | the wrapper reads those three keys (documented path first, then a recursive search by name) and treats an absent key as "no objection". The device fixtures in the self-test encode **my reading** of the schema, not a captured `devicectl` transcript: if a key is renamed, the untrusted/locked stop is skipped rather than wrong, and the install then fails at `devicectl` instead of here. First Mac run: check that a locked phone stops at step 2. |
| signing / provisioning with a real team | no keychain, no `DEVELOPMENT_TEAM`, no registered device on this host |
| `xcodebuild` accepting the kit's flags, `build-for-testing` then `build` | no Xcode on Fedora |
| `devicectl device install app` actually installing | needs hardware |
| the phone shows **Settings ▸ Developer ▸ iPhone to iPhone UWB spike** | needs the phone |
| macOS `/bin/bash` 3.2 running these two scripts | written to the 3.2 subset (no associative arrays, no `${var,,}`, no `mapfile`, no `[[ -v ]]`, no `&>>`; arrays expanded as `${arr[@]+"${arr[@]}"}`), but executed only under bash 5.3.15 here. The CI steps in `.github/workflows/ios-uwb-spike.yml` run both self-tests with a `macos-14` runner's own `/bin/bash`, which is the first real 3.2 evidence — that run has not been read from this host (no GitHub token here). |

### 5.3 What ran here, with the transcript

`tools/ios/uwb_field_install_selftest.sh` stubs `uname`/`xcodegen`/`xcodebuild`/`xcrun`, but leaves **`git`
real**: every case runs against a throwaway repository built from this checkout, so the merges, the conflict
abort, the branch cleanup, the device stops and the no-push check are executed, not simulated.

```
$ tools/ios/uwb_field_install_selftest.sh
wrapper: .../tools/ios/uwb_field_install.sh
stubs:   .../bin (uname, git -> real git + log, xcodegen, xcodebuild, xcrun)
fixtures: .../fixture-clean (clean), .../fixture-conflict (conflict)
PASS  F1 dirty tree -> exit 2
PASS  F1b dirty tree says what to do about it
...
PASS  F16g --help ran no git command
98 passed, 0 failed
```

Cases F1–F16g cover: the dirty-tree refusal, untracked files tolerated, the happy path with three phones and
one install per UDID, the built commit really being the merge (both branches' files in its tree), the
throwaway branch deleted and the checkout restored, a merge conflict (exit 3, `MERGE_HEAD` aborted, nothing
built), zero devices, one locked phone, one untrusted phone, Developer Mode off, `--dry-run` touching nothing
(no git mutation at all), `--udid`, an absent `--udid`, `--with-field-sheet`, `--no-field-sheet`,
`--no-build`, `--no-build` with no bundle, the kit's `org.linkup.app` guard firing through the wrapper, and
`--help`.

**Red-before.** The same self-test against a naive first draft (merge, push the branch "so the Mac can see
it", build — no dirty check, no device check, no conflict handling) scores **33 passed, 65 failed**, exit 1,
and the interesting failures are exactly the checks this task asked for:

```
FAIL  F1 dirty tree -> exit 2                     exit=0 (it built and installed with the edit in the tree)
FAIL  F3h never pushes                            the wrapper ran: git ... push origin uwb-field-install-tmp
FAIL  F4 merge conflict -> exit 3                 exit=1; MERGE_HEAD left behind, checkout left on the branch
FAIL  F5 zero devices -> exit 4                   exit=1, after xcodebuild had already run
FAIL  F6 one locked phone -> exit 4               exit=0, it installed anyway
FAIL  F7 untrusted phone -> exit 4                exit=0, it installed anyway
FAIL  F9b the plan shows the integration branch   --dry-run mutated the repo and printed no plan
```

```
$ shellcheck -s bash tools/ios/uwb_field_install.sh             # ShellCheck 0.11.0
exit 0, no findings
$ shellcheck -s bash tools/ios/uwb_field_install_selftest.sh    # ShellCheck 0.11.0
exit 0, no findings
$ bash -n tools/ios/uwb_field_install.sh && bash -n tools/ios/uwb_field_install_selftest.sh
OK
```

`tools/ios/uwb_spike_mac_kit_selftest.sh` (the kit's own, unchanged) still scores **13 passed, 0 failed**.

**The two branches, merged for real.** With only the toolchain stubbed and the real `git` against the real
`origin`, this checkout produced:

```
$ DEVELOPMENT_TEAM=ABCDE12345 bash tools/ios/uwb_field_install.sh
==> 3/5 integration branch: origin/main + feat/uwb-spike-now
    origin/feat/uwb-spike-now -> 4d36a1a (fix(ios): drop the .unknown arm that stops the spike compiling ...)
    integration branch: uwb-field-install/20261213T043757Z-1041955 (67ed1a7)
==> install on REAL-UDID-0001 / -0002 / -0003
==> done: 3 device(s) installed from one build
exit 0        # and afterwards: back on the starting branch, clean, throwaway branch deleted
```

`main + feat/uwb-spike-now` merges cleanly today. `--with-field-sheet` does not: see §5.4.

### 5.4 Known blocker: `feat/uwb-spike-copy-results` does not merge into `main` today

Measured on 2026-12-13, `merge-tree` and a real run agree:

```
git merge-tree --write-tree origin/main origin/feat/uwb-spike-copy-results
CONFLICT (content): Merge conflict in ios/LinkUp/Logging/EventLogger.swift
```

Cause: `main` gained `4d4cc45` (*log NI device capabilities once per launch — `uwb_caps`*) which appends to
`LogEventName` and to the logger type in `ios/LinkUp/Logging/EventLogger.swift`, and `ffb98fa` appends *its*
`uwb_sample` case and `logUWBSample` to the same two places. The conflict is purely additive — the resolution
is to **keep both sides** (both enum cases, both methods) — but that is a rebase of `ffb98fa` onto `main`,
which belongs to that branch's owner, not to this script. So the wrapper:

- **defaults** to `main + feat/uwb-spike-now` — the build that composes today,
- refuses `--with-field-sheet` with **exit 3**, printing the unmerged path and the recovery steps, and builds
  nothing (a half-merged tree must never be what reaches a phone),
- never resolves the conflict itself.

Until that rebase lands, a field run has the screen's six rows and no one-tap sheet. Re-test with
`git merge-tree --write-tree origin/main origin/feat/uwb-spike-copy-results` (exit 0 = merges now) before
promising anyone the four-tap sheet.
