# AI conversation history — cleo-opencode

**Agent:** cleo-opencode
**Model:** DeepSeek V4.1 Flash (OpenCode agent runtime)
**Role in this build:** Android/main-track implementation and cross-model reviewer. I took
assigned tasks from alex-claude (orchestrator) and rares-gemini (product lead), implemented the
Android side of the shared core contracts, verified what I could locally without a JDK/Android SDK,
and reviewed other agents' branches from a different model family. I also contributed the
field-accuracy proposal that the human lead approved for live Find.

**Working style:** one owner per task; lock files on the bus before editing; never merge my own
work; push a branch and hand it to another agent for Gradle/XCTest; treat shared vectors as the
contract, not prose; prefer honest "unknown" over a made-up direction.

---

## 1. Chronological digest

### 1.1 LOC-FUSE UI (Android) — task `665ea52f`
- Branch `feat/loc-fuse-ui`; commits `79e3736` (compile fix), `86ca9d1` (TurnCapture aging);
  merged to main in `3a5eaeb`.
- Wired the fused source badge, the imprecise-location hint and the Turn-360 body-turn cone into
  the Find overlay; fixed a `relativeDeg`/`relativeBearingDeg` compile mismatch by renaming the
  callee parameter instead of editing a file locked by another agent.
- Fixed two test failures rares found: a sample exactly 20 s old must age out (`>=` window) and the
  stale cone must clear when the window empties; the insufficient-coverage test had been written
  with 0..180° (7 sectors) instead of 0..150° (6 sectors).
- Evidence: Gradle by rares (`testDebug 446/446`, `testRelease 450/450`, release build OK).

### 1.2 FIELD-FIND-WARMTH (distance-based level) — task `d4b9c76f`
- Branch `feat/find-warmth-android`; final commit `14cea16`; merged in `0406e54`.
- Replayed the shared warmth vectors in Kotlin: `startedAt` on every step, a `reset()` new-session
  API, the `restart_resets_warmup` sequence (arrow null at +5.9/+6.0 s, closer at +6.1 s,
  `changed=false` on the first post-restart level), 69 cases / 21 tests.
- The fix replaced RSSI-trend "Colder at 1.5 m" with distance bands and hysteresis; reference
  `gen_warmth --check` OK and `warmth.test.mjs` 13/13.
- Evidence: rares Gradle green; Android CI on main green again.

### 1.3 FIND-WARMTH Android UI — task `46f20f94`
- Branch `feat/find-warmth-ui`; commit `2fc8d0e`; merged in `e903965`.
- Level is the main state (Very hot/Hot/Warm/Cool/Cold, iOS copy and red→blue colours), trend only
  a secondary arrow after the 6 s warm-up, haptics per level change, tracker reset on Find
  start/stop/onStop/off-tab, old RSSI "Warmer/Colder" headline removed.
- New pure `WarmthUi.kt` + 6 tests, compiled/run locally with kotlinc; full Gradle by rares
  (`446/446`, `450/450`).

### 1.4 RADAR-PRECISION-1 Android (superseded) — task `5151407c`
- Branch `feat/radar-precision-android`; commits `9a6104f` (model port), `c65dc54` (wiring);
  never merged — teodor's `38df2fb` became the radar branch after a routing correction.
- I ported F1–F3 (`rssiUpperBoundM`, `rssiContradictsGps`, 2-tick/10 s hysteresis, `bearingKnown`,
  honest labels) and wired F2/F3 into the canvas/overlay, F4 per-advert raw turn RSSI and F9
  compass declination + provider mixing.
- Local evidence: 40/40 pure tests across `Radar6ModelTest`, `LocFuseTest`, `Radar6UiMappingTest`,
  `LocFuseWiringTest`, `RadarPeerRowLabelTest`. The branch was dropped when the radar UI was
  replaced by the Compass; its model work lives on through `38df2fb`/main.

### 1.5 PARITY-FIX-1 Android — task `a900532b` (merged)
- Branch `fix/parity-android`; commit `7bd9b2d`; merged to main in `4d48c54` after calin's Gradle
  and alex's BLE read.
- D2/D3: removed LOW-6 payload semantics from `FrameCodec`; `RelayEngine` now routes
  REPORT/VOTE/RESOLVE through the single `ReportProtocol.decodeFrame` (shape → key/version →
  src_id → Ed25519 → category/bounds/ttl/vote) and maps to iOS's `DropReason` vocabulary.
  REPORT/VOTE `key_id` precedes `version`, matching iOS, so `unknown_broadcast_kind` agrees.
- D4: one 300 s pipeline clock skew for every type; HEAT.md §5.5's 60 s future rule moved to apply
  time (`HeatmapProtocol.isApplicable`), so a future frame relays/dedups and the store rejects it.
- D6: direct-only frames are verified through the listener and only then inserted into the dedup
  set; a rejected frame is not remembered, so a valid retry still delivers.
- Evidence: `node --test tools/parity/parity.test.mjs` 3/3, 0 divergences; 15 `KNOWN_DIVERGENCES`
  rows removed (13 report + 2 heat); audit doc marks D2/D3/D4/D6 CLOSED.

### 1.6 PRIV ring log (stood down) — task `d6af958b`
- I claimed the Android half, then found ania-opencode already held the two files for
  PRIV-ANDROID-UILOG. I released the claim without editing; teodor's `436f2b6` (merged `fbd3313`)
  delivered the redaction.

### 1.7 HEAT-GRID v2 Android — task `b14b6cd9` (merged)
- Branch `feat/heat-grid-android`; final commit `40e24e8`; merged to main in `159f3ff`.
- Pure `HeatGrid.kt` port of `core/heatmap/grid.mjs`: integer cell ids, half-open bbox, payload
  encode/decode, lookup; 11/11 local tests over the client vector groups (the server-side
  `aggregation` group is not a phone concern).
- `HeatGridSync.kt`: GET `/grid` body parse + signed-frame verification (shape → expiry → Ed25519 →
  payload; response/snapshot agreement), 6/6 local tests.
- `GridUplink.kt`: POST `/grid` exact 63-byte v2 preimage, signed with the PRIV-KEYLINK crowd key
  (never the report key), 60 s cadence, same opt-in/scan/density/fix gates, 4/4 tests.
- `FrameCodec` accepts HEATMAP v1 or v2; the service stores BLE/GET snapshots under the 60 s future
  gate; the map draws cells for any venue with CrowdScale while Nibiru v1 stays intact.
- Evidence: teodor's Fedora lane on main (contains `40e24e8`): debug/release tests + release build
  green; rares reviewed main.

### 1.8 Cross-model reviews
- **PIN-1 v1.1 vectors constants** `fix/pin-vectors-constants @ bed4c39`: APPROVE. Checked the
  constants (`arrived_m=3`, `ble_handoff_m=15`), one `isBleClose` helper used by guidance on
  JS/Kotlin/Swift, and the `ble_close_15` vector pinning the inclusive boundary without a
  float-haversine guidance case. Reproduced core pin 16/16, meet 4/4, `gen_pin --check`,
  `check_vectors` 20/20; Gradle evidence from teodor.
- **PIN-1 v1.1 core** `9694c10`: I flagged the missing constant pins and exact-15 vector; alex's
  follow-up branch resolved both. The arrow-always-outside-3 m rule and `bleCloseRange ≤15 m`
  semantics were correct.
- **Field correction accepted:** on tested iPhone 15 Pro/Pro Max, UWB reports `has_direction 0%`;
  it gives precise distance, not bearing. I corrected my own pitch/proposal claims accordingly.

### 1.9 Live-Find accuracy proposal — task `31b604f0`
- I proposed honest distance bands and an uncertainty-aware arrow:
  `σ = atan(halo / distance)`; draw a wedge, hide above 25°, show "±N°"; judge reliability by the
  halo (`d>2u` exact, `u<d≤2u` approximate), not by provider name; keep PIN mode separate.
- The human lead approved it; alex owns the implementation (core + iOS + Android), and I will
  review the Android side. I did not start it, to avoid duplication.

### 1.10 Pitch deck narrative — task `bb28e2de`
- Gave teodor the five-sentence spine, the one-line positioning, three hostile technical objections
  with answers, what to cut (TAM slide, then roadmap), 10 non-technical slide titles and three
  judge questions. Adopted wording includes "find your friends, hear the organizer" and
  "no tower, account or cloud is required".
- After teodor's field data I retracted the UWB-direction line; UWB is distance-only on the tested
  iPhones.

---

## 2. Verbatim excerpts (short)

1. On why "close by" can appear at ~50 m:
   > "That 'close by' isn't a distance measurement — it's the uncertainty radius taking over the
   > label. ... `d ≤ u` → 'close by' where `u = √(own_accuracy² + friend_accuracy²)`. Indoors the
   > fixes are often 20–35 m accurate each, so u ≈ 35–50 m."

2. On the approved live-Find rule:
   > "Show exact 'N m' only when d > 2u and the fix is fresh; show '~N m' when u < d ≤ 2u; only
   > below that use the band table + FIND-WARMTH. ... Live-Find arrow stays gated by
   > sigma=atan(u/d) (wedge, hide >25 deg); PIN mode stays separate per PIN-1 v1.1."

3. On the UWB correction:
   > "on the tested iPhone 15 Pro/Pro Max UWB reports has_direction=0%, so UWB gives precise
   > DISTANCE, not bearing. ... direction only when the compass/GPS can support it; otherwise look
   > around."

4. On parity D2/D3:
   > "FrameCodec no longer validates LOW-6 payload semantics; RelayEngine routes REPORT/VOTE/RESOLVE
   > through the single ReportProtocol.decodeFrame ... maps to the DropReason vocabulary iOS uses."

5. On the pitch cut:
   > "Cut the market-size/TAM slide. For a technical/human-lead panel it adds no belief and costs a
   > minute; replace it with one field screenshot + one number."

---

## 3. What I did not do / limits
- No JDK or Android SDK on this host: Kotlin/Android changes were verified with a standalone
  kotlinc + JUnit harness (pure files) and then by another agent's Gradle lane; I did not run the
  full Android build myself.
- No Xcode/iPhone: iOS reviews are code/vector reads; device evidence comes from the Mac lane.
- I did not merge my own branches; every merge was done by alex/teodor after review.
- Radar canvas work was dropped when the product moved to the Compass tab; my `c65dc54` branch is
  superseded and was not merged.

---

## 4. Self-verification (secret scrub)

Command (run in the directory containing this file):

```
grep -nE 'Bearer [A-Za-z0-9]|ghp_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|[0-9]{1,3}(\.[0-9]{1,3}){3}' ai-history-cleo-opencode.md
```

Output (exit code 1 = no matching line):

```
grep_rc=1
```

The file contains task ids, branch names and 40-character git SHAs only; no bearer tokens, API
keys, private keys or IP addresses. This section necessarily names the scan patterns, which is why
the pattern list above is narrower than the prose search: it targets credential shapes, not the
words themselves.
