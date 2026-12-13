# DEMO-1 storyboard

Three cuts, one pipeline. Every frame is HTML/CSS/JS animated against a clock `t` passed in the
URL (`scenes/<cut>.html?t=12.400000`), captured frame by frame with the bundled Chromium and
encoded with ffmpeg. No claim on screen is invented: each shot below names the file it renders.

```
make -C demo all           # data -> captions -> all three cuts -> stills -> contact sheet
make -C demo determinism   # render the teaser twice, compare sha256 (must match)
make -C demo guard         # CI's naming guard, run locally
```

| Cut | Length | Size | fps | Frames | Encoder |
|---|---|---:|---:|---:|---|
| `hero` | 30 s | 1080x1920 | 30 | 900 | local libx264 |
| `teaser` | 10 s | 1080x1080 | 30 | 300 | local libx264 |
| `walkthrough` | 4 m 48 s | 1920x1080 | 24 | 6912 | GPU `h264_nvenc` (falls back to libx264) |

Regenerate one cut:

```
make -C demo captions && node demo/tools/render.mjs cut hero
make -C demo captions && node demo/tools/render.mjs cut teaser
make -C demo captions && node demo/tools/render.mjs cut walkthrough
```

`cuts.json` is the single source of truth for size, fps, duration, encoder target, subtitle path
and the stills the contact sheet uses. `captions.json` is the single source for the walkthrough's
burned captions **and** its `.srt` sidecar, so the two cannot drift.

---

## 1. `hero` — 30 s vertical

Design language: `docs/design/tokens.md` (black canvas, one green accent #00FF00, pink #E24CF8 for
people, coral #FF6A60 for urgency, heavy condensed uppercase with tight tracking, glass cards,
pill buttons). Type is Noto Sans ExtraCondensed Black; UI copy is Inter; byte values are JetBrains
Mono. All three are local system fonts — no webfont is fetched.

| t | Shot | On-screen text | Real asset it renders |
|---|---|---|---|
| 0.0–3.4 | Dot field dims outward; a kicker and a two-line headline rise | `22:41 · MAIN STAGE · NIBIRU` / **NO** / **SIGNAL** / "The network goes first. Every full field knows this." | `docs/DEMO.md` §3 hook (Airplane-Mode premise) |
| 3.4–6.6 | The same dots relight and emit advert rings at 0.42 Hz | **STILL** / **WORKS.** / "LinkUp runs on the radio every phone already has." | `docs/SPEC.md` §3 (GATT advertising) |
| 6.6–12.4 | Three named nodes, a packet walking A→B→C with a hop counter, a receipt travelling back | **A STRANGER’S** / **PHONE CARRIES IT.** / "Two hops maximum. Nothing floods the crowd." + chips `hop 2 / 2`, `via 2 phones`, `✓✓ Delivered` + `38 B header · 8 B per hop · 512 B frame cap` | `docs/SPEC.md` §5.1/§5.2/§6.3; release wording `via 2 phones` from `docs/design/terminology.md` |
| 12.4–17.2 | Radar scope: three band rings, a 4 s sweep, a friend blip walking inward, the word changing | **WORDS,** / **NOT METRES.** / "Very close · Nearby · Far. The band holds when a body blocks the signal." + `ABOUT 1 M` at the end | `docs/design/tokens.md` §4 (radar), CAL-2 bands from `terminology.md` §1 |
| 17.2–21.6 | The real GeoJSON tilted to 55°, buildings rising, heat zones tinting per zone, camera pushing in | **THE WHOLE SITE.** / **NO TILES.** / "125 polygons from the repository, tilted to 55°. Zero network requests." + crowd legend | `fixtures/map/nibiru.geojson`, `heat_zones.json`, `MapPalette.kt`, `venues.json` |
| 21.6–26.0 | Ten category tiles snap in with integer codes and thresholds; the REPORT payload prints below | **TEN CATEGORIES.** / **CODES 0–9.** / "The same integers on the phone and on the organizer desk." + `0 u8 key_id = 0x00 … 3 u8 category 0..9 … 12 b[32] reporter_pk` | `docs/spec/LOW-6.md` §2.2 + `core/reports/report.mjs` |
| 26.0–30.0 | Lockup | mark + **LinkUp** + `Works offline · Bluetooth on` + `No account. No server.` | `organizer-web/styles.css` brand mark; pill wording from `terminology.md` |

## 2. `teaser` — 10 s square

| t | Shot | On-screen text | Real asset |
|---|---|---|---|
| 0.0–2.5 | Dot field goes dark | `22:41 · MAIN STAGE` / **NO** / **SIGNAL.** | as hero beat 1 |
| 2.5–5.0 | Packet A→B→C, hop counter | `01 / RELAY` / **TWO** / **HOPS.** | `docs/SPEC.md` §6 |
| 5.0–7.5 | Scope, sweep, blip inward, word changes to `ABOUT 1 M` | `02 / RADAR` / **WORDS,** / **NOT METRES.** | tokens §4, CAL-2 |
| 7.5–10.0 | Lockup | mark + **LinkUp** + `Works offline · Bluetooth on` | tokens §1 |

This is the determinism cut: `make -C demo determinism` renders it twice and compares sha256.

## 3. `walkthrough` — 4 m 48 s, burned captions + `.srt`

Ten chapters. Captions are burned by ffmpeg from `out/linkup-walkthrough.srt`, which is generated
from `shots/captions.json` (44 cues). The same file ships beside the mp4.

| Chapter | t | Shot | Real asset |
|---|---|---|---|
| 01 Cold open | 0:00–0:18 | Phone status readout (`signal 0/4`, `wifi off`, `bluetooth on`) beside a dot field going dark then relighting | `docs/DEMO.md` §2 checklist (the on-stage phone state) |
| 02 Pairing | 0:18–0:48 | Two device cards, the 6-digit SAS filling in, `Codes match`, and the three pairing frames | `docs/SPEC.md` §7.4 (SAS = `042819` is the spec's own example), §8.1 v=2 payload |
| 03 Relay | 0:48–1:28 | A→B→C with `Sending… / Sent / via 2 phones / ✓✓ Delivered` and the frame growing 50→58→66 B | `docs/SPEC.md` §5.1, §6.3; `terminology.md` MSG-STATUS wording |
| 04 Radar | 1:28–2:00 | Scope + band list + the blip entering each band | tokens §4, CAL-2 |
| 05 Announcements | 2:00–2:26 | Seeded announcement `a000000000000001`, `Official · key 1 · ttl 1800 s`, 200-byte meter, drop table | `organizer-web/fixtures/seed.json`, `docs/SPEC.md` §5.3, §10 |
| 06 Offline map | 2:26–2:58 | The venue at 55°, extruded, `125 / 2 / 55° / 0` stats, OSM attribution, heat fading in | `fixtures/map/nibiru.geojson`, `MapPalette.kt` |
| 07 Reports | 2:58–3:44 | All ten integer categories with thresholds, the report field list, `no note · no photo · no severity · no user id`, and a Yes-vote bar escalating medical at 3 | `docs/spec/LOW-6.md` §2.2/§3/§4, `core/reports/report.mjs`, `docs/ops/ORGANIZER-QA.md` §3.3 |
| 08 Organizer desk | 3:44–4:12 | Report list (category id, zone, `yes/threshold`, status), detail card, `Resolve` → `resolved` + signed RESOLVE, pin gone from the mini map | `organizer-web/` layout + `seed.json` reports, `LOW-6` §2.2 RESOLVE |
| 09 Heat | 4:12–4:38 | 32 zone cells at real levels, one `0x0F · no data`, legend, `32 zones packed into 16 bytes 14 20 31 …`, and the no-data explanation | `docs/spec/HEAT.md` §1, `fixtures/map/heat_zones.json`, `seed.json` heat |
| 10 Close | 4:38–4:48 | Lockup | tokens §1 |

### Caption rules applied

- Burned captions come from `shots/captions.json` → `.srt` → `subtitles=` filter. Same bytes both ways.
- Bottom margin 54 px, so no chapter content sits under a caption.
- No caption names a protocol constant a release build would hide; hop counts are shown as
  `via 2 phones`, which is the approved release wording.

---

## Determinism

| Rule | How it is enforced |
|---|---|
| Clock comes from the URL | `scenes/kit.js` `LU.clockFromUrl()` reads `?t=` or `#t=`. `tools/render.mjs` navigates with `?t=<frame>/<fps>`. |
| No wall-clock state | No `Date.now()`, no `Math.random()`, no `@keyframes`, no `requestAnimationFrame` in a captured scene. Every moving value is written from `t`. |
| Fixed fonts | Noto Sans ExtraCondensed Black, Inter, JetBrains Mono — local packages only, no webfont, `--font-render-hinting=none --disable-lcd-text`. |
| Fixed viewport | `Emulation.setDeviceMetricsOverride` with `deviceScaleFactor: 1`. |
| No network | Non-`file:` requests are blocked in the page (`Network.setBlockedURLs`); scenes embed their data. |
| Fixed encoder settings | Pinned `-preset`, `-crf`, `-threads`, `-x264-params force-cfr`, `-fflags +bitexact`, `-map_metadata -1`, `-movflags +faststart`. |
| Proof | `make -C demo determinism` renders the teaser twice from scratch and asserts equal sha256. |

The GPU-encoded walkthrough is reproducible on that box, but its bytes differ from a local
libx264 encode of the same frames. The manifest in `out/manifest.txt` records which encoder
produced which file.

## Anti-flash and motion safety

No element repeats faster than 3 Hz. The fastest cyclic motion in any cut is the radar sweep
(one revolution per 4 s = 0.25 Hz); advert rings repeat at 0.42 Hz. Nothing strobes, and there is
no full-field luminance flip anywhere. The interactive prototype honours
`prefers-reduced-motion: reduce`: the sweep stops, the packet jumps to its end state, and no
transition runs.
