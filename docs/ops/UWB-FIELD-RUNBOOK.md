# UWB-FIELD-RUNBOOK — the four-mark iPhone↔iPhone pass, and the evidence it has to leave behind

| | |
|---|---|
| Grades | `docs/spec/UWB-FINDING.md` §5.1 **field check A** (the iPhone pair): closes the `uwbSigmaM = 0.3 m` prior, and answers §5.1 row 1 — *does a non-camera arrow exist at all* |
| Replaces | the hand-transcribed field sheet. `docs/ops/UWB-FIELD-TEST.md` §4 still defines the four tape marks and the pass bars; this doc is the operating procedure around them, plus the log evidence that used to be pulled by hand and lost |
| Build | `main` for everything else; the spike screen is `feat/uwb-spike-now` @ `4d36a1a`, the one-tap sheet + `uwb_sample` writer is `feat/uwb-spike-copy-results` @ `ffb98fa` |
| Tooling | `node tools/uwb/uwb_sample_report.mjs` (§3), tested by `tools/uwb/uwb_sample_report.test.mjs` |
| Spec refs | `UWB-FINDING` §1.3 (σ precedence), §5.1, REQ-C; `docs/spec/UWB-CAPABILITY.md` §4 (freshness, `maxAgeSec = 3`); `docs/spec/LOC-FUSE.md` §8–§9 (`radar_plot`, the BLE/GPS ladder) |
| Spike rig | `docs/ops/IOS-UWB-SPIKE.md` §4 (exchange), §4.1 (the six screen rows), §4.2 (`uwb_sample`) |

> **On citations.** `docs/ops/IOS-UWB-SPIKE.md` is **not** on `main` — it ships with the spike itself, on
> `feat/uwb-spike-copy-results` @ `ffb98fa`. Every other path this doc cites is on `main`. If you are reading this on
> `main` and the spike doc is missing, that is why: `git show origin/feat/uwb-spike-copy-results:docs/ops/IOS-UWB-SPIKE.md`.

Everything below that a person does on a phone was **not executed on the host this doc was written on** (Fedora, no
Xcode, no device). §8 says exactly what was run and what was quoted from source instead.

---

## 0. What this run decides, and the one thing it still cannot

A run produces two independent records of the same four tape marks: the **`uwb_sample` records** each phone writes
while the spike screen is open (§4.2 of the spike doc), and the **sheet** the copy button puts on the pasteboard
(§7). The log is the numbers; the sheet is the story. Neither is allowed to be reconstructed from the other by hand.

| This run decides | This run does **not** decide |
|---|---|
| Is there a *measured* direction at 0.5 / 1 / 3 m with camera assistance **off** — and at 5 m | Android ↔ Android (`UWB-FINDING` §5.2 is blocked: no second UWB-capable Android on the roster) |
| The real distance σ per mark, which replaces the 0.3 m prior (`uwbSigmaM`) instead of citing it | Android ↔ iPhone (separate accessory-compatible mode, API 36+, `UWB-CAPABILITY` §2) |
| Whether the arrow that *is* drawn survives obstruction and an overhead hold (§1.5) | Whether the shipped `RadarUWBCoordinator` path behaves the same: the writer is the **spike** session only (§4.2 of the spike doc says so explicitly) |
| Whether the phone ever fell back to BLE/GPS while the operator believed it was ranging (F4) | Anything in a release build: `uwb_sample` is inside `#if DEBUG` on both the event name and the writer |

**Hardware, stated once:** both phones must be U1-or-later iPhones. If the peer token says
`refused: peer_no_precise_distance` on any mark, that pair cannot produce this run at all — record it as `BLOCKED`,
not as a failed pass.

---

## 1. The protocol

### 1.0 Before anyone walks into the room

1. **Same build on both phones** — `feat/uwb-spike-copy-results` @ `ffb98fa`, Debug configuration (a release build
   has no `uwb_sample` writer and no sheet section, so the run would produce nothing to read).
2. **Developer Mode on**, both phones, and the app installed by Xcode (`ios/LinkUp/Views/DeveloperView.swift` is
   reachable only from a Debug build's Settings).
3. **A tape measure and four marks**: 0.5 m, 1 m, 3 m, 5 m from a fixed point. Tape the marks to the floor; do not
   pace them out. Optional fifth mark at 8 m if the room allows (`UWBSpikeMark.fieldKit` includes it as optional).
4. **Charges above 50 %** on both; a phone that sleeps mid-run stops the session by design (spike doc §4.1).
5. **Nothing else in the room moving.** Bodies and furniture between the phones are the obstruction pass (§1.5), not
   part of the four-mark walk.
6. **Agree the roles before the first tap**: one operator **stays put** all run (§1.2) — this is the detail that
   makes the tape mean anything.
7. Note the **wall-clock UTC time** when the four-mark walk starts (`date -u`), or pull one log per mark and use the
   label mode (§3.3). The report attributes rows by `ts_ms`, so a "10:02" with no timezone is a refusal, by design.

### 1.1 The four marks

| Mark | Tape | What it is there for | Graded? |
|---|---|---|---|
| 0.5 m | closest | the near field: does the OS produce a bearing when the phones are almost touching, and does the distance stay sane below 1 m | **yes** |
| 1 m | | the reference mark; the obstruction pass (§1.5) runs here too | **yes** |
| 3 m | | mid-range, where `UWB-FINDING` §5.1 expects the direction to start failing | **yes** |
| 5 m | | beyond the arrow-grade range — the distance should still be honest, the direction is expected to be `no` | no (reported, never graded) |
| 8 m | furthest | optional, only if the room is big enough | no |

`Samples with a direction > 0` at 0.5 / 1 / 3 m is the pass criterion (§5). The 5 m and 8 m marks exist so a pass
cannot be quoted from the two easy marks alone.

**One honest gap:** `UWB-FINDING` §5.1 lists `0.5 / 1 / 2 / 3 / 5 / 8 m`. The field kit's four marks and the sheet's
buttons are `0.5 / 1 / 3 / 5` (+ optional 8), so **2 m is not a button** — if you want the §5.1 row for 2 m, record it
by hand: stand at a hand-measured 2 m, wait the same 20 s, and note the time so §3 can attribute the rows
(`--required` never grades it, but the window still prints it).

### 1.2 One operator stays put — and why the tape depends on it

**Phone A is placed once, at the 0 end of the tape, and does not move for the whole run.** B walks to each mark,
stands on it, holds, and taps. Then B walks to the next one.

If both people move, every "mark" is measured in a different geometry and the four rows are not one run — the tape
distance in the sheet is then only the operator's intention, not a measurement. B returning to A between marks is
fine; A going to B is not.

The exchange (spike doc §4, steps 3–5) happens **before** the walk starts, because a phone can only show its QR
while its own screen is on the spike page:

| # | Phone A (stays put) | Phone B (walks) |
|---|---|---|
| 1 | Settings ▸ Developer ▸ **iPhone to iPhone UWB spike**. Wait for the QR. | Same. |
| 2 | Write down: model, iOS version, `Archived token: N B`, `Code fingerprint`, and `Precise distance` / `Direction` / `Extended distance`. | Same. |
| 3 | Hold the phone up. | **Scan** A's QR → `Peer UWB code captured.` Tap **Done** to get back to B's own QR. |
| 4 | **Scan** B's QR → A's field fills. Tap **Done**. | — |
| 5 | **Start ranging**, allow the Nearby Interaction prompt. | **Start ranging**, allow the prompt. |
| 6 | Wait for `Phase: running` and `Samples` climbing before the first mark. | Same. |

**Do not press `New code` after step 4.** It mints a fresh discovery token, the other phone's code goes stale, and
the session then produces samples on neither phone — which reads exactly like F1/`no peer` if you have not seen it
happen (spike doc §4; §6 F2).

### 1.3 The 20-second rule, and chest height

At each mark:

1. B stands on the tape mark, **facing A**, phone held **screen-up at chest height** (roughly 1.2–1.4 m, the same
   height as A's), arm relaxed, not overhanging the mark.
2. **Wait 5 s** — the product holds a direction for `arrowExitSec` (`FIND-COMPASS`); a sample taken in the first
   second is not the steady state.
3. **Stay 20 s total.** The writer is rate-limited to the first sample, then **at most one record per second, plus
   every `has_direction` flip** (`UWBSpikeSampleRateLimit`), so ~20 s buys ~20 records per phone — twice the 10 per
   mark that `UWB-FINDING` §5.1 asks for, and enough for the p90 to mean something.
4. At ~20 s press **`Record <mark> m and copy the sheet`** once. The button names the mark it will record
   (`0.5`, then `1`, `3`, `5`, then the optional `8`). A second tap at the same mark is a **new row marked
   `(repeat N)`**, never an overwrite.
5. Walk to the next mark. Four marks = four taps + one paste.

Do not lock a screen, do not answer a notification, do not switch to the Home screen: backgrounding stops the
session by design and the `Phase` row leaves `running` (sheet warnings catch a row captured that way, but the 20 s
at that mark are simply gone — go back and redo it).

### 1.4 What "screen up at chest height" is buying

`UWB-FINDING` REQ-C and `minHorizontalProjection = 0.05` mean the bearing is a **horizontal** bearing: two phones
held at very different heights, or one flat on a table, put the peer outside the horizontal plane and the OS
reports no angle at all. A run that holds phones differently at each mark cannot separate "no direction at 3 m"
from "the phones were not horizontal at 3 m".

### 1.5 The two passes that catch a lying arrow

After the four marks, still on the same session (record these **by hand** — the sheet says so itself, because the
app cannot see a body or a hold height):

| Pass | Do | Must happen |
|---|---|---|
| **Obstruction** | at 1 m, step a body between the phones | the arrow goes within the 5 s hold, the label gains `· direction unknown`, and the sheet's `age_s` after the tap shows how old the last real bearing was |
| **Overhead** | hold B directly above A | no arrow, `direction unknown` (the shipped `UWBDirectionMath` refuses below `minHorizontalProjection = 0.05`) |
| **Camera A/B** (optional, doubles the run) | repeat the walk with `Camera assist control run` **on** | a second set of numbers. A camera-assisted angle is **not** a radio measurement (`UWB-FINDING` §5.1); if an arrow only appears in this pass, *that* is the §5.1 row-1 answer |

Rows from camera-on and camera-off runs must never land in one table; the sheet warns (*rows disagree on camera
assistance*) and the log cannot tell them apart at all — which is why the pull happens **per pass** (§3.3).

---

## 2. What each row means

Six screen rows are the measurement (`IOS-UWB-SPIKE.md` §4.1). Three log keys are the evidence (§4.2). One column
each in the report (§3).

| Screen row | Sheet column | `uwb_sample` key | Read it as | It is never |
|---|---|---|---|---|
| `Distance (raw)` — `%.2f m` | `distance_raw_m` (`0.00` / `no sample`) | `distance_cm` (int, `-1` = no finite distance) | the OS's raw range for the last sample; the tape check's numerator. `median − tape` is the error | a distance the OS did not report. `no sample` on screen, `-1` in the log, excluded from every quantile in §3 |
| `Relative azimuth` — `%.1f°` / `nil` | `azimuth_deg` (`nil` when the OS gave none) | **not logged** — only `has_direction` | the OS-measured bearing. `nil` is an answer, not a gap: it is the "no direction" finding | `0.0°`. `nil` and `0.0` are different facts |
| `Age` — `%.2f s` | `age_s` | `age_ms` (ms since the sample was observed; ~0 at the write site) | how old the last bearing is; a large `age_ms` after obstruction is the honest number to quote | a freshness flag. `has_direction` says the OS *measured* a bearing, `age_ms` says how old it is, and neither draws an arrow |
| the arrow | `arrow` (`yes (37°)` / `no`) | **not logged** | whether the product would draw an arrow **right now** — that also needs the 5 s hold and the gate (`UWB-FINDING` REQ-C) | the same question as `has_direction`. `has_direction: true` with no arrow is expected and is exactly what §1.5 tests |
| `Samples with a direction` next to `Samples` | `direction_samples` as `d/total` | counted from `has_direction` | **the decisive number** for the pass (§5) | a per-second number. The log is rate-limited, so the report's count is a floor on what the screen saw |
| `label` (verbatim) | `label` in a code span | **not logged** | the copy the operator actually read: `~3.2 m`, `~3.2 m · direction unknown`, `Close by, no direction` (`UWB-FINDING` §6.5 / REQ-C) | rewritten copy. The sheet keeps it verbatim because a changed string is a finding |

Two consequences worth stating in the finding:

- **`has_direction` is not "we would draw an arrow".** It is "the OS delivered `relativeAzimuthDegrees` for this
  sample". `SPIKE-COPY-RESULTS` deliberately did not log `mode == .arrow`, because conflating the two would make
  the log claim arrows the screen refused.
- **The log has no tape column.** `mark_m` is the operator's tape mark, which the app cannot measure — that is why
  even the one-tap sheet needs one tap per mark, and why §3 has an explicit `--mark` attribution step.

---

## 3. Turning the pulls into the table

### 3.1 Usage — the field command first

```bash
# ONE COMMAND, no flags. The marks are the bursts in the log: a > 10 s gap between uwb_sample records is the
# walk to the next mark, so four taps come back as four marks in field-kit order (0.5 / 1 / 3 / 5 m).
node tools/uwb/uwb_sample_report.mjs phoneA.jsonl phoneB.jsonl
```

That prints, per mark and per phone: sample count, `distance_cm` p10/median/p90, `sigma`, `no_dist`, the
`direction` count and share, `age_ms`, and the `PASS`/`FAIL` verdict. Nothing to copy out of a notebook, no
timestamps to type, no Markdown to assemble. If the log does **not** split into four bursts it labels them
`M1…Mn` and says so rather than guessing which mark is missing (a mark with no samples leaves no burst).

Name the marks yourself when you want to:

```bash
# four marks attributed by timestamp (the pull-once-per-run workflow)
node tools/uwb/uwb_sample_report.mjs \
  --mark "0.5 m=2026-12-13T10:00:00Z..2026-12-13T10:00:20Z" \
  --mark "1 m=2026-12-13T10:01:00Z..2026-12-13T10:01:20Z" \
  --mark "3 m=2026-12-13T10:02:00Z..2026-12-13T10:02:20Z" \
  --mark "5 m=2026-12-13T10:03:00Z..2026-12-13T10:03:20Z" \
  phoneA.jsonl phoneB.jsonl

# one mark per pull (the operator pulled the log after each mark and named the file)
node tools/uwb/uwb_sample_report.mjs --mark "3 m" phoneA-3m.jsonl phoneB-3m.jsonl

# windows from a file, machine-readable output, different graded marks
node tools/uwb/uwb_sample_report.mjs --marks marks.json --json phoneA.jsonl phoneB.jsonl
node tools/uwb/uwb_sample_report.mjs --required 0.5,1,3,5 --mark "5 m" phoneA.jsonl
```

### 3.2 The columns

| Column | Meaning |
|---|---|
| `phone (dev)` | the per-install hex id from every LOG-v1 record (`EventLogger.deviceIdHex`). One row per input file; the same `dev` in two files is **refused** (exit 2) because it would count one phone twice |
| `samples` | `uwb_sample` records attributed to this mark on this phone |
| `dist_cm p10` / `median` / `p90` | quantiles of `distance_cm`, R-7 (linear interpolation) — the same definition as NumPy's default and `statistics.quantiles(method='inclusive')` |
| `sigma` | `(p90 − p10) / 2.5632`, a robust Gaussian σ in cm. **This is the number that replaces the 0.3 m prior**; `—` when there are fewer than two measurements |
| `no_dist` | samples with `distance_cm = -1`. Counted, never averaged in as 0 |
| `direction` / `direction %` | samples with `has_direction = true`, and that count as a share of `samples` |
| `age_ms med` / `age_ms max` | how old the samples were when written |

### 3.3 Attribution, and what it refuses

- **No `--mark` at all** = auto: marks are the `ts_ms` bursts (§3.1), graded in order, labels `M1…Mn` unless the
  count is four.
- **`--mark LABEL=START..END`** attributes by `ts_ms`. Timestamps are epoch ms or ISO-8601 **with an offset**
  (`Z`, `+02:00`). An offset-less "10:02" is refused rather than assumed to be UTC.
- **`--mark LABEL`** (no window) means "every sample in every file is this mark" — the pull-per-mark workflow. Two
  bare labels are refused as ambiguous.
- Overlapping windows are refused: a sample inside both would be counted twice.
- Samples that fall in **no** window are reported as a hole in the evidence (exit 1), never folded into the nearest
  mark. A tape note and a phone clock that disagree is a finding, not a rounding problem.

Exit codes: `0` every graded mark has samples and at least one direction; `1` readable but **not a pass** (a graded
mark with no samples, a graded mark with zero direction, unattributed samples, or an unreadable line); `2` no
evidence can be produced at all (bad arguments, unreadable file, duplicate phone).

### 3.4 The four fixtures (this is what the refusals look like)

`node --test tools/uwb/uwb_sample_report.test.mjs` runs all four; they are also the reviewable examples:

| Fixture pair | What it is | Report |
|---|---|---|
| `good_phone_a/b.jsonl` | two phones, direction at 0.5/1/3 m, none at 5 m, two `-1` distances | exit 0, `RESULT: PASS` |
| `zero_direction_phone_a/b.jsonl` | the session ran at every mark and the OS measured **no** bearing anywhere | exit 1, `FAIL` at every graded mark — the "no direction at all" outcome, which is a result, not a broken rig |
| `gap_phone_a.jsonl` | one phone, 1 m never recorded, two samples between marks | exit 1, `no samples` for 1 m (no table at all), plus the unattributed-sample hole |
| `duplicate_phone_a.jsonl` + `…_copy.jsonl` | the same phone pulled twice | exit 2, `duplicate phone`, nothing printed |

Real output from the good fixtures (byte-identical to the tool; this is the shape to paste into the finding):

```
## mark 0.5 m (graded) — 2026-12-13T10:00:00.000Z .. 2026-12-13T10:00:20.000Z

| phone (dev)      | samples | dist_cm p10 | median |  p90 | sigma | no_dist | direction | direction % | age_ms med | age_ms max |
| :---------------- | -------: | -----------: | ------: | ----: | -----: | -------: | ---------: | -----------: | ----------: | ----------: |
| a1b2c3d4e5f60718 |      21 |          52 |     60 |   68 |   6.2 |       0 |        21 |      100.0% |          0 |          0 |
| 0f1e2d3c4b5a6978 |      18 |        56.7 |   63.5 | 70.3 |   5.3 |       0 |        18 |      100.0% |          1 |          1 |

all phones: 39 sample(s), 39 with a direction, 0 with no finite distance (`distance_cm` = -1, excluded from p10/median/p90 rather than counted as 0).
```

and the refusal, from the gap fixture:

```
## mark 1 m (graded) — 2026-12-13T10:01:00.000Z .. 2026-12-13T10:01:20.000Z

no samples: no phone log holds a uwb_sample record in this window.
Refusing to print a distance, a direction count or an age — an empty mark is a hole in the run,
not a zero (`docs/ops/UWB-FIELD-RUNBOOK.md` §2).
```

---

## 4. Pulling `linkup-events.jsonl` off a phone

The file is `linkup-events.jsonl` in the app's **Documents** container (`EventLogger.defaultFileName`), a 5 MB ring
buffer — a long session can push the *early* marks out, so pull after the run, not the next morning.

### 4.1 In-app export (no Mac needed — do this one first)

Settings ▸ Developer ▸ **Gate 2 Event Log (LOG-v1)** ▸ **Export log (.jsonl)**
(`ios/LinkUp/Views/DeveloperView.swift`, `ShareLink(item: appState.logFileURL)`). Share to Files, AirDrop, Mail, or
a chat to yourself. Do it on **both** phones and keep the file names apart (§4.5).

The same screen shows `Device ID` and `Events` — read the id off both phones here and write it on the tape notes.
That is the `dev` the report groups by, and matching it by eye first is how a duplicate pull is caught before §3
refuses it.

### 4.2 `devicectl` from a Mac with the phone plugged in (Xcode 15+)

```bash
# 1. find the phone
xcrun devicectl list devices

# 2. find the app container for org.linkup.app on that device
xcrun devicectl device info apps --device <UDID> --bundle-id org.linkup.app

# 3. copy the log out (appDataContainer = the Documents container the file lives in)
xcrun devicectl device copy from \
  --device <UDID> \
  --domain-type appDataContainer \
  --domain-identifier org.linkup.app \
  --source Documents/linkup-events.jsonl \
  --destination ./phoneA-linkup-events.jsonl
```

`--source` is relative to the app data container root, which is why it carries the `Documents/` prefix. These
commands are **quoted from the tooling docs, not run on this host** — there is no Mac and no attached iPhone here.

### 4.3 Xcode: Devices and Simulators

Window ▸ Devices and Simulators ▸ select the phone ▸ **Installed Apps** ▸ `LinkUp` ▸ `⋯` ▸ **Download Container…**,
then right-click the `.xcappdata` bundle ▸ Show Package Contents ▸ `AppData/Documents/linkup-events.jsonl`. Same
file, no shell.

### 4.4 Files app: not available today

The app does **not** set `UIFileSharingEnabled` / `LSSupportsOpeningDocumentsInPlace` (`ios/project.yml` has no such
key), so `Documents` is not browsable in Files or Finder. Use §4.1/§4.2/§4.3. If someone adds the key later, this
paragraph is the thing to delete.

### 4.5 Naming, and the checks before you trust a pull

Name each file by phone and, when you pulled per mark, by mark: `phoneA-3m.jsonl`. Never `linkup-events.jsonl` twice
in one directory.

```bash
# does this pull contain the event at all?
grep -c '"ev":"uwb_sample"' phoneA.jsonl
# the three keys, verbatim
grep '"ev":"uwb_sample"' phoneA.jsonl | head -3
# did this phone fall back to BLE/GPS in the same window? (see F4)
grep '"ev":"radar_plot"' phoneA.jsonl | head -3
```

`grep -c` returning `0` is a result, not a broken pull: go to §6 **F0** before concluding anything.

---

## 5. Pass / fail

Run §3 and read the verdict block. The three levels are deliberately separate, because "we got numbers" and "we got
the number this check exists for" are different claims.

### P1 — the pass criterion (`UWB-FINDING` §5.1, row 1 of §2.1)

> **`Samples with a direction` > 0 at 0.5 m, 1 m and 3 m**, with camera assistance **off**.

That is the whole pass. The report prints exactly this:

```
  0.5 m: PASS — 39/39 samples carried a direction
  1 m: PASS — 16/25 samples carried a direction
  3 m: PASS — 3/29 samples carried a direction
  5 m: info — 0/17 samples carried a direction
```

- `PASS` at all three graded marks → **the pair is `arrow`-capable without camera assistance**, and §5.1 row 1 is
  answered for this pair on this build.
- `FAIL` at any graded mark → that mark has **no measured bearing**, and the honest finding is distance-only at that
  distance. Do not re-run until it passes; report the distance at which it stops.
- `NO SAMPLES` at any graded mark → the run is incomplete (§6 F0/F1/F2). It is **not** a pass and not a fail.

### P2 — the distance, against the tape

Bars are **provisional, not spec** — derived from the 0.3 m prior with margin (`UWB-FIELD-TEST.md` §4), and the
entire point of the run is to replace them:

| Tape | `\|median − tape\|` | `sigma` column |
|---|---|---|
| 0.5 m | ≤ 50 cm | ≤ 30 cm |
| 1 m | ≤ 50 cm | ≤ 30 cm |
| 3 m | ≤ 50 cm | ≤ 30 cm |
| 5 m | ≤ 100 cm | ≤ 50 cm |

Both are read straight off §3's table. A pass here means the cited `uwbSigmaM = 0.3` is not optimistic; a `sigma`
above the bar while `median` is on the tape means the prior moves to the measured value and `WALK_BEARING`'s gate
(`UWB-FINDING` §2.3) is not opened by this run.

### P3 — the log exists at all

At least ~10 `uwb_sample` records per mark per phone (`SPIKE-COPY-RESULTS` §4.2: 1/s rate limit, 20 s per mark). A
mark with 1–2 records means the writer was attached late or the operator left early; say so in the finding instead
of quoting a median from three samples.

### What a pass does **not** mean

It does not mean the shipped radar draws an arrow: the log's writer is the spike session and the product
`RadarUWBCoordinator` path still logs nothing. It does not mean Android can do it, and it does not authorise enabling
the flag in a release build.

---

## 6. Failure taxonomy

Every entry has the same four parts: **what the screen shows**, **what the log shows**, **the check that tells it
apart from its neighbours**, and **what to do**. Diagnose in this order — F0 first, because "no log at all" looks
identical to everything else from the outside.

### F0 — no writer: the file exists and holds zero `uwb_sample` records

| | |
|---|---|
| Screen | everything looks fine; `Samples` climbing, distance live |
| Log | `grep -c '"ev":"uwb_sample"'` = **0**, while `peer_seen` / `radar_plot` / `tx_frame` lines are present |
| Tell-apart | the phone is a **Release** build (`uwb_sample` is `#if DEBUG`), or the log was pulled from a different phone than the one that ranged (§4.1 Device ID), or the spike screen was closed before the pull (the writer is attached on `onAppear` and only then) |
| Do | reinstall the Debug build, keep the spike screen open through the pull, and check the `Device ID` on both sides |

### F1 — no peer: the session never produces samples at any mark

| | |
|---|---|
| Screen | `Phase` never reaches `running`, or `running` with `Samples` stuck at 0; no distance at any mark |
| Log | zero `uwb_sample` records **and** no `Age`/azimuth history — indistinguishable from F0 on disk, so use the screen |
| Tell-apart | **both** phones silent → the pair never started: this entry. **One** phone silent → the token reached only one side: F2. `Phase: stopped · peer_no_precise_distance` (the screen's own words) → the peer token says the other phone cannot range precisely, i.e. a non-U1 iPhone or a token from the wrong app |
| Do | check both models against `UWB-CAPABILITY` §2, then re-do the exchange from §1.2. File as `BLOCKED` with the two model names — this is not a bug |

### F2 — token not exchanged (or exchanged, then invalidated)

| | |
|---|---|
| Screen | `Phase` stays `token ready` and never reaches `running · direction expected: …`; or one phone runs and the other stays `token ready`; or `Checksum mismatch: expected … read …`; or the scanner sheet closes and the other phone's field stays empty |
| Log | nothing at all (F0/F1 shape), sometimes one sample on one phone only |
| Tell-apart | **the fingerprints.** Both sheets print `Code fingerprint`; if they do not describe the two codes actually exchanged, the token is stale. The classic cause is `New code` being pressed after the exchange (spike doc §4: *do not*) |
| Do | rescan rather than retype (typing is where `Checksum mismatch` comes from), then start both sessions again. A session that has no token exchange can never log a sample, so no amount of waiting helps |

### F3 — sigma too wide: the distances are real and too noisy to quote a mark from

| | |
|---|---|
| Screen | distance shown, possibly jumping (e.g. `1.42 m`, `0.81 m`, `1.19 m` at the 1 m mark) |
| Log | `samples` present, `no_dist` low, but the report's `sigma` column over the P2 bar (30 cm at 0.5–3 m), and/or `p10…p90` spanning more than a metre |
| Tell-apart | a **bias** (median off the tape, tight spread) is a different finding from **noise** (median on the tape, wide spread). Wide spread with `has_direction: false` everywhere is F4's cousin: the radio is ranging badly, not the arrow failing |
| Do | report the measured `sigma` per mark as the run's result and say the 0.3 m prior does not hold at that distance. Re-run only to test a *cause* (crowd, obstruction, phone in a pocket, camera assistance) — not to get a nicer number. `UWB-FINDING` §1.3 makes the measured σ win over the prior; this is that mechanism doing its job |

### F4 — GPS-only fallback: the number on screen was never the radio

| | |
|---|---|
| Screen | the friend row / radar shows a distance and possibly a bearing, and the operator believes the UWB session is running — often because the spike screen was backgrounded or never started |
| Log | zero `uwb_sample` in the window, **but** `radar_plot` records in the same window with `label` (`exact`/`approx`/`close`) and `bearing` (`LOC-FUSE` §8–§9). That combination is the BLE/GPS ladder answering, not UWB |
| Tell-apart | `UWB-CAPABILITY` §4's precedence: a fresh UWB fix (`maxAgeSec = 3`) shows `source: uwb`; a BLE sighting ≤ 60 s shows `Nearby · approximate distance` with **no** direction; a GPS-derived point only has a bearing when `d > 2u` (`LOC-FUSE` F2). So a bearing with no `uwb_sample` record inside 3 s of it is a GPS bearing, and there is no such thing as an RSSI arrow (`UWB-FINDING` REQ-B) |
| Do | if `grep '"ev":"radar_plot"' | head` shows lines while `uwb_sample` is empty, the run measured **nothing** about UWB: re-do it with the spike screen in the foreground. File the confusion, not a distance |

Two rules that keep this taxonomy honest:

1. **`no_dist` is not a failure.** `distance_cm = -1` means the OS refused a distance for that sample; a mark with
   some `-1` and a healthy median is a normal near-field run. A mark that is *all* `-1` with `direction: 0` is F1.
2. **A mark with 0 samples is never a zero.** It is a hole. The report refuses to print a number for it, and so does
   the finding.

---

## 7. The sheet button ↔ these rows

`UWBSpikeResultsSheet.markdown(capturedAt:)` (`ios/LinkUp/Radar/UWBSpikeResultsSheet.swift`, `SPIKE-COPY-RESULTS`)
puts a paste-ready Markdown block on the pasteboard; one tap per mark. Its six measured columns are the six §4.1
screen rows, so the paste and the log describe the same instant:

| Sheet column | Screen row it froze | Same fact in the log (`uwb_sample`) | In §3's table |
|---|---|---|---|
| `mark_m` (`0.5`, `1`, `3`, `5`, `8 (optional)`, `… (repeat N)`) | the button's own label | **not present** — the app cannot measure the tape | `--mark` attribution (label or window) |
| `distance_raw_m` (`0.00` / `no sample`) | `Distance (raw)` | `distance_cm` (cm; `-1` = no finite distance) | `median` / `p10` / `p90` / `sigma` |
| `azimuth_deg` (`37.4` / `nil`) | `Relative azimuth` | only `has_direction` (bool) | `direction` / `direction %` |
| `age_s` (`0.42` / `nil`) | `Age` | `age_ms` | `age_ms med` / `age_ms max` |
| `arrow` (`yes (37°)` / `no`) | the drawn arrow | **not present** (arrow also needs the 5 s hold + gate) | — (the sheet is the only record) |
| `direction_samples` = `d/total` | `Samples with a direction` / `Samples` | counted from `has_direction`, rate-limited → a lower bound | `direction` |
| `label` (verbatim, in a code span) | the row text | **not present** | — (the sheet is the only record) |

The sheet also carries what the log deliberately does not: `local`/`peer` capabilities
(`precise/direction/extended`), `archived token: N B`, `code fingerprint`, `camera assistance` (`on`/`off`/`mixed`),
a per-row `mode · reason · phase · camera assist` line, and a `Warnings` block (rows disagree on camera assistance /
captured while the session was not running / no sample at a mark / marks with no tap). **None of that is in
`uwb_sample`**, by design: three keys, no coordinates, no token, no peer id — so the two records cannot be
reconstructed from one another, and a finding quotes **both**:

- the **sheet** goes into the finding as the narrative row (it has the label, the arrow, and the phase the row was
  captured in);
- the **table from §3** is the numbers (it has the quantiles over the whole 20 s, not one instant);
- if they disagree, the disagreement is the finding. A `distance_raw_m` of `1.02` with a `median` of `164 cm` means
  the tap froze an outlier, and both are true.

The sheet's own footer says it plainly: the obstruction, overhead and background passes are **not** in the block,
because the app cannot measure them — record those by hand, next to the pasted sheet.

---

## 8. Provenance: what was run, what was quoted

**Run on this host** (Fedora, Node 22, no Xcode, no device):

```
node --test tools/uwb/uwb_sample_report.test.mjs     # 19 tests, 0 failures
node --test core/vectors.test.mjs                    # 6 tests, 0 failures (incl. "every test file on disk is
                                                     # named by a CI step" — the new suite is named in
                                                     # .github/workflows/ci.yml)
node tools/uwb/uwb_sample_report.mjs …               # on all four fixtures; the two pasted blocks in §3.4,
                                                     # and the PASS/FAIL verdicts in §5, are that output
python3 statistics.quantiles(method='inclusive')     # independent check of the R-7 quantiles in the fixtures
```

CI wiring: `.github/workflows/ci.yml`, fixtures job, `node --test tools/uwb/uwb_sample_report.test.mjs` — the
step was removed once to confirm `core/vectors.test.mjs` goes red and names the file (it does).

**Quoted, not executed here** (no Mac, no iPhone, and SwiftUI does not build on Linux):

- every phone-side step in §1 (the exchange, the 20 s hold, the tap) — from `docs/ops/IOS-UWB-SPIKE.md` §4/§4.1 and
  `UWBSpikeResultsSheet`/`UWBSpikeSession`/`UWBSpikeSampleLog` at `feat/uwb-spike-copy-results` @ `ffb98fa`;
- §4.1's in-app export path, from `ios/LinkUp/Views/DeveloperView.swift` (`ShareLink(item: appState.logFileURL)`);
- §4.2's `devicectl` commands — from Apple's `devicectl` usage, **not** run here, so treat a wrong flag as likely
  and fall back to §4.1/§4.3;
- the `sigma`/`mark_m` arithmetic that would come from a real run: the fixtures are **synthetic** (two made-up
  `dev` ids, hand-built distances), so §3.4's numbers demonstrate the report, not UWB.

Nothing in this document required a code change to the ranging path, and the tool touches no phone, no build and no
wire format: it reads files a human pulled.
