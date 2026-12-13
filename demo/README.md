# demo/ — DEMO-1 render pipeline

Deterministic, script-driven video for LinkUp. Scenes are HTML/CSS/JS animated against a clock `t`
passed in the URL, captured frame by frame with the bundled Chromium, encoded with ffmpeg.

```
make -C demo all           # data -> captions -> 3 cuts -> stills -> contact sheet
make -C demo determinism   # teaser rendered twice, sha256 must match
make -C demo prototype     # rebuild prototype.html from the template + generated data
make -C demo guard         # CI's naming guard, locally
make -C demo clean
```

Outputs land in `demo/out/` (frame sequences and parts are deleted as they are consumed).
`demo/contact-sheet.png` is committed; `demo/out/` is not.

| File | What it is |
|---|---|
| `Makefile` | every target; exports `TMPDIR` so nothing writes to `/tmp` |
| `shots/cuts.json` | size, fps, duration, encoder target, subtitle path, stills — the source of truth |
| `shots/captions.json` | the walkthrough's captions; generates the `.srt` that is also burned in |
| `scenes/kit.css`, `kit.js` | the design language from `docs/design/tokens.md`, plus clock-driven motion helpers |
| `scenes/kit-map.js` | offline 3D map: orthographic tilt of the real GeoJSON, `MapPalette.kt` colours |
| `scenes/hero.html`, `teaser.html`, `walkthrough.html` | the three cuts |
| `scenes/data.js` | **generated** — every number on screen, from `core/reports/report.mjs` and `fixtures/` |
| `prototype.html` | **generated**, self-contained interactive prototype (no CDN, no network) |
| `tools/cdp.mjs` | minimal Chrome DevTools Protocol client (no npm dependency) |
| `tools/render.mjs` | frame pump, parallel chunks, ffmpeg, stills |
| `encode-remote.sh` | ships a PNG sequence to the GPU box and pulls back the mp4 |
| `contact-sheet.png` | **committed** — 3840 px sheet built by the pipeline |

## How frames are captured

The playwright npm module is neither installed nor installable offline, so the bundled Chromium
binary is driven directly over the DevTools Protocol:

```
~/.cache/ms-playwright/chromium-1259/chrome-linux64/chrome --headless=new --remote-debugging-port=0
```

`tools/cdp.mjs` opens one browser process per worker, sets an exact viewport with
`Emulation.setDeviceMetricsOverride` (deviceScaleFactor 1), navigates to
`scenes/<cut>.html?t=<frame>/<fps>`, waits for `document.fonts.status === "loaded"` **and**
`window.LU.ready`, then loops `Runtime.evaluate(LU.renderAt(t))` + `Page.captureScreenshot`.

Speed notes: `Page.captureScreenshot` with `optimizeForSpeed: true` takes ~73 ms per 2 MP frame
instead of ~120 ms with the default PNG encoder (lossless either way).

There is **no per-frame process path**. An earlier version spawned one Chromium per frame for a
"fallback"; on this host that reached 113 Chromium processes and starved the machine. It was
removed, not disabled.

### Host resource discipline

This workstation is shared with other agents, so the renderer is deliberately timid:

| Rule | Implementation |
|---|---|
| one browser per worker | `renderSlice()` opens a single `openPage()` for a whole slice and drives `LU.renderAt(t)` between screenshots |
| at most 2 workers | `HARD_MAX_WORKERS = 2`; `--workers` is clamped, never trusted |
| reel in the encoder | ffmpeg is recycled every `--segment 180` frames and runs `-threads 2` |
| frames never buffered | PNGs are written straight into `ffmpeg.stdin` (local cuts) or to disk one at a time (GPU cuts) |
| refuse to start when the host is tight | `requireMemoryAtStartup()` exits **3** below `--min-free-mb` (default 2048) instead of piling on |
| back off mid-run | `waitForMemory()` pauses the loop (resumable, nothing lost) if the host drops below half the gate |
| crash granularity | segments are 180 frames, so a crash costs seconds, not a cut; GPU frame sequences resume by skipping frames already on disk |
| no orphans | every browser and ffmpeg is tracked; `process.on('exit'|'SIGINT'|'SIGTERM'|'uncaughtException')` kills them, and pages are closed with `Target.closeTarget` before `Browser.close` |
| Chromium footprint | `--disable-dev-shm-usage`, `--js-flags=--max-old-space-size=256`, `--renderer-process-limit=1` |

Measured for the full three-cut run: **peak 20 processes / ~2.5 GB RSS** (2 workers × ~10
Chromium processes + 2 ffmpeg), against 113 processes before the rewrite.

## Remote encoder (Windows + NVIDIA)

Long cuts are encoded on a second machine. Frames are still rendered locally; only the encode moves.

| | |
|---|---|
| host | `Teodor@192.168.100.93` (`AORUS-PERSONAL`, Windows 10/11, default ssh shell is `cmd.exe`) |
| key | `~/.ssh/id_ed25519` (key only, no password) |
| gpu | NVIDIA GeForce RTX 2060 SUPER, 8 GB VRAM, driver 610.74 |
| cpu / ram | AMD Ryzen 5 2600X / 8 GB |
| disk | `C:` ≈ 12 GB free — **the real limit, not the GPU** |
| ffmpeg | `C:\Users\Teodor\AppData\Local\Microsoft\WinGet\Links\ffmpeg.exe` (`h264_nvenc`, `hevc_nvenc`, `av1_nvenc`) |
| tar | `C:\WINDOWS\system32\tar.exe` (bsdtar, reads a tar stream on stdin) |

Encoder flags used there:

```
-c:v h264_nvenc -preset p5 -rc vbr -cq 21 -b:v 0
-pix_fmt yuv420p -profile:v high -fps_mode passthrough
-colorspace bt709 -color_primaries bt709 -color_trc bt709
-movflags +faststart
```

`-fps_mode passthrough` is the modern spelling of `-vsync 0`; the box's ffmpeg rejects `-vsync`
entirely (`Unrecognized option 'vsync'`), and so does the local ffmpeg 9.0.3. Passthrough keeps the
output frame count exactly equal to the rendered frame count, which is what the check after every
encode asserts.

What `encode-remote.sh` does, in order:

1. Preflight: ssh reachable, `h264_nvenc` listed by the remote ffmpeg, sequence smaller than the
   remote budget (`LU_REMOTE_MAX_BYTES`, default 6 GB), and enough free space on `C:` for the
   extract plus headroom.
2. `tar -cf -` the PNG sequence straight into `ssh … "tar -xf - -C <remote temp>"` — no local
   archive, no second copy.
3. Writes `encode.bat` **here**, scp's it over, and runs it. No nested quoting across ssh.
4. `scp` the mp4 back.
5. `ffprobe -count_frames` the result and compare to the number of PNGs rendered. A mismatch is an
   error, never a warning — a silent dropped frame is the failure mode this guards.
6. Delete the remote temp directory, always: a `trap … EXIT INT TERM` plus an explicit call.

If any step of the preflight fails it prints the reason and falls back to local libx264 rather than
failing the pipeline, so `make -C demo all` still works when the box is off. `--no-fallback` turns
that into a hard error for CI.

Per-cut choice lives in `shots/cuts.json`:

| cut | `encode` | why |
|---|---|---|
| `hero` (30 s, 1080x1920) | `local` | short; keeps a render working without the box |
| `teaser` (10 s, 1080x1080) | `local` | the determinism cut must be byte-stable locally |
| `walkthrough` (4 m 48 s, 1920x1080) | `remote` | 6912 frames — the encode worth moving |

Determinism caveat: the GPU-encoded walkthrough rebuilds identically on that box, but its bytes
differ from a libx264 encode of the same frames. `out/manifest.txt` records which encoder produced
which file, and the determinism gate runs on the teaser, which is always local.

## What is on screen, and where it comes from

`tools/gen-data.mjs` builds `scenes/data.js` and nothing on screen is hand-typed:

| Data | Source |
|---|---|
| 10 LOW-6 categories, thresholds, TTLs | `core/reports/report.mjs` (`CATEGORIES`) |
| Report set, heat snapshot, POIs, announcements | `organizer-web/fixtures/seed.json` |
| Venue geometry, heights, heat-zone polygons | `fixtures/map/nibiru.geojson`, `heat_zones.json`, `venues.json` |
| Stage widget seed | `fixtures/widget-seed.json` |
| Frame sizes, hop trace, MTU, frame cap | derived in the generator from `docs/SPEC.md` / `LOW-6` §2 |

Two things the reviewer will check, and why they are right on screen:

- **LOW-6 categories are integers 0..9.** The tiles, the desk list and the phone prompt all show the
  code beside the label, and the REPORT payload prints `3 u8 category 0..9` at offset 3.
- **There is no severity field.** `docs/ops/ORGANIZER-QA.md` §3.3 says a report carries "category,
  6-decimal stored position, zone, created time, exact yes/no, threshold, status. No note/photo/
  severity/user id exists." The walkthrough prints exactly that list, and the line
  `no note · no photo · no severity · no user id` appears in both the video and the prototype.

The product is spelled **LinkUp** everywhere; `make -C demo guard` runs the same check as CI.

## Interactive prototype

`demo/prototype.html` is one file (~95 KB), no CDN, no network, no build step to open it. Five
sections, keyboard and pointer:

| Section | What it does |
|---|---|
| Radar | Green scope with the three CAL-2 band rings and a sweep; the friend blip walks between bands. `←` `→` change band, `H` flips heading-up. |
| Relay | `Space`/`Enter` sends a message A→B→C with a hop counter, status chips and the frame growing by 8 bytes per hop. |
| Map | The real 125-feature venue at 55°, drag to rotate, `+`/`−` zoom, `0` reset, `H` toggles the heat layer. |
| Desk | All 20 seeded reports with integer category codes; `↑` `↓` to move, `Space`/`Enter` to resolve. Resolving marks the report and sends the signed-frame story. |
| Heat | The 32-zone band at real levels, one `0x0F` no-data zone, arrow keys to step zones, and the packed 16-byte nibble dump. |

`1`–`5` switch sections. With `prefers-reduced-motion: reduce` the sweep stops, the packet jumps to
its end state and no transition runs; the footer says which mode is active.

## House rules this pipeline follows

- `TMPDIR=$HOME/.cache/tmp`, never `/tmp` — the Makefile exports it and the renderer refuses to run
  with `TMPDIR=/tmp`.
- No copyrighted music at all: the cuts are silent, and no audio stream is written.
- Nothing on screen flashes faster than 3 Hz (fastest cycle: the radar sweep at 0.25 Hz).
- No secrets, tokens or credentials in any file. The remote script takes a key *path*, never a key.
- Zero changes outside `demo/`. The app, the specs and the fixtures are read-only inputs here.
