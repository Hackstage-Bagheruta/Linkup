# DEMO-1 — deterministic demo videos + interactive prototype

Task `f6df5dc6`. Everything here is self-contained under `demo/`; no app source is touched.

## One command

```bash
make -C demo all
```

This writes:

- `demo/out/hero.mp4` — 30 s, 1080×1920, 30 fps
- `demo/out/teaser.mp4` — 10 s, 1080×1080, 30 fps
- `demo/out/walkthrough.mp4` — 180 s, 1920×1080 (15 fps capture → 30 fps encode)
- `demo/out/walkthrough.srt` — sidecar captions
- `demo/out/contact-sheet.png`
- `demo/out/manifest.json` — paths, bytes, sha256, dimensions
- `demo/prototype.html` — single self-contained interactive file

## Requirements

- Node 22+ (uses global `fetch`/`WebSocket`; tested on Node 26).
- Chrome or Chromium. The renderer looks for `CHROME_BIN`, then
  `/Applications/Google Chrome.app/…`, then a bundled Playwright Chromium under
  `~/.cache/ms-playwright/chromium-1259/…`. If none is present, set `CHROME_BIN`.
- `ffmpeg` with `libx264`. On this workstation Homebrew provides `/opt/homebrew/bin/ffmpeg`.
- `TMPDIR` is used for the throwaway Chrome profile; do not point it at `/tmp` if the box has a quota.

## How it works

`render.mjs` launches one headless Chrome with CDP, sets the viewport, navigates to
`scenes/story.html?cut=<cut>`, then calls `window.setFrame(t)` and `Page.captureScreenshot` for every frame.
Scenes read only the `t` parameter and the fixed seed data; there is no `Date.now()` or unseeded randomness.
Each cut is encoded by ffmpeg with `libx264`, `-pix_fmt yuv420p`, `+faststart` and `-bitexact` metadata.

`make -C demo test` renders the teaser twice into separate frame directories and compares the sha256 of the
complete frame sequence (it fails if any frame changes).

## GPU path

`encode-remote.sh` is optional and intentionally not required: `192.168.100.93` was unreachable from this
workstation on 2026-12-13 (TCP 22/445/3389 = “No route to host”). The local libx264 path is the source of truth.
When the operator enables sshd or a share on the GPU box, run:

```bash
DEMO_GPU_USER=linkup ./demo/encode-remote.sh 192.168.100.93
```

It probes port 22, copies the local MP4s, re-encodes with `hevc_nvenc`/`h264_nvenc` and copies them back.

## Prototype

Open `demo/prototype.html` directly from disk (no server). Tabs: Radar, Messages, Map & heat, Organizer.
It has no network requests, no external assets and no build step. `prefers-reduced-motion` disables the radar
sweep and the packet animation. The data is the same deterministic `organizer-web/fixtures/seed.json` fixture;
the desk resolve button mutates only the page-local copy.

## Asset provenance

- `assets/*.png`: physical iPhone captures already in `docs/ui-ref/ios/`.
- `scenes/data.js`: generated from the ORG-SEED fixture; never contains real attendee data.
- Map geometry in the videos/prototype is schematic; the app’s real map is MAP-v1.
- No third-party logos/music/fonts; system fonts only; no audio track.
