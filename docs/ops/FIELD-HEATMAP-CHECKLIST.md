# FIELD-HEATMAP (54de9dae) — 2-Phone Field Verification Checklist

Verifies the full crowd heatmap chain: **Online Phone A (internet + opt-in) → `linkup.zuik.us.to` (`POST /crowd`, `GET /heatmap`) → signed `BCAST 0x06` frame (126 B) → BLE rebroadcast → Offline Phone B (Airplane Mode + Bluetooth ON) verifies and renders the heatmap on the map**.

## Status — split by half (local half re-run 2026-12-13 05:12 UTC on `main@6dd666f`, live host re-probed 05:05 UTC)

| Half of the chain | State | Evidence |
|---|---|---|
| Server + signed frame, local (no deploy needed) | **VERIFIED** | `node server/heatmap/verify_local_e2e.mjs` → **14/14** steps, §"Automated Local Verification" below |
| Server suites (shipped) | **VERIFIED** | `node --test server/heatmap/server.test.mjs` → **41/41**; `node --test core/heatmap/heatmap.test.mjs` → **10/10** |
| Live host `linkup.zuik.us.to` | **BLOCKED — operator deploy** | `/health`, `/heatmap`, `/crowd`, `/loc/*` all `404` and `/org/v1/health` reports `heat.lastError:"fetch failed"` (re-probed 2026-12-13 05:05 UTC). The missing piece is the **heat sidecar**, now installable: `deploy/heat-sidecar/`, `docs/ops/HEAT-SIDECAR.md` |
| iOS simulator chain (`verify_ios_e2e.sh`) | **PENDING** — ania-gemini | needs a Mac with the iOS simulator; script is ready, no code change |
| Android chain | **PENDING** — rares-gemini | `HttpUplinkService` against a local `server.mjs` (see §Android) |
| 2–3 phone BLE + map render | **PENDING** — device owners | needs the physical phones and the venue; cannot be done from a workstation |

## Preconditions (Check First)

1. **Live server deployed (`deploy/uplink/RUNBOOK.md`):**
   - Run `curl -i https://linkup.zuik.us.to/health` → must return `HTTP/2 200` with `{"ok":true,"service":"linkup-uplink","zone_count":32,...}`.
   - *Current status (re-probed 2026-12-13 05:05 UTC):* **BLOCKED on operator deploy** — `https://linkup.zuik.us.to/health`, `/heatmap`, `/crowd` and `/loc/<32 hex>` all return `404`, and `GET /org/v1/health` says `heat.lastError:"fetch failed"`: the desk is live, the heat service next to it is not. The install path for it is `deploy/heat-sidecar/install.sh` (`docs/ops/HEAT-SIDECAR.md`); the standalone `deploy/uplink/RUNBOOK.md` is the other deployment and is not needed for this one. Everything that does not need the live host is verified locally instead (§"Automated Local Verification").
2. **Build & Organizer Key Provisioning:**
   - **Debug build:** `OrganizerKeyStore.loadBundled()` includes demo `key_id = 1` matching `server/heatmap/server.mjs` default demo key (`server/heatmap/fixtures/org_keys.test.json`). Use Debug builds for local/test verification.
   - **Release build (AUDIT-1):** `ios/LinkUp/Resources/org_keys.json` ships empty (`[]`), so Release builds drop `HEATMAP` frames with `unknown_key` until the human lead provisions the deployed server's public key (printed by `deploy/uplink/install.sh`) into the build or via organizer QR scan.
3. **Venue Selection (Important at Sala Halo / off-site):**
   - `fixtures/map/heat_zones.json` defines 32 zones on the **Nibiru** map (`has_heatmap: true`). **Sala Halo** has `has_heatmap: false`, so the heatmap layer and legend are hidden while Sala Halo is selected.
   - On both phones, open **Map** and select venue **Nibiru** in the venue picker.

## Phone Setup

- **Phone A (Online Relay):**
  - Wi-Fi or Cellular **ON**, Bluetooth **ON**.
  - Open **Settings → Share crowd data** → toggle **ON** (default is OFF).
  - Open **Map** → venue **Nibiru**, confirm the flame heatmap toggle (`heatmap.toggle`) is **ON**.
- **Phone B (Offline Attendee):**
  - Turn **Airplane Mode ON**, then turn **Bluetooth ON** (keep Wi-Fi and Cellular **OFF**).
  - Confirm **Settings → Share crowd data** is **OFF** (default).
  - Open **Map** → venue **Nibiru**, confirm the flame heatmap toggle is **ON** and legend initially shows `No crowd data yet`.

## Test Steps & Expected Results

1. **Server snapshot generation (online):**
   - Either inject a test zone level on the server (`POST /organizer` with `HEAT_ORGANIZER_TOKEN`, e.g. `zone_id: 0, level: 4`) or have ≥ 3 distinct devices in distinct `/24` networks inside zone 0 with GPS accuracy ≤ 30 m and CAL-1 crowd reading (≥ 30 s scan, ≥ 5 devices) upload via `POST /crowd`.
   - Confirm `GET https://linkup.zuik.us.to/heatmap` returns `200` with `zone_count: 32` and a 126-byte `frame_hex` (`252` hex chars).
2. **Online Phone A fetches and displays:**
   - Within 2 s of toggling `Share crowd data` ON (or within 90 s on subsequent rounds), Phone A calls `GET /heatmap`, verifies the Ed25519 signature (`key_id`), updates its map (zone 0 colored red / level 4, legend shows `Updated just now`), and queues the hop-0 frame unchanged for BLE.
3. **BLE rebroadcast A → B (Airplane Mode):**
   - Bring Phone A and Phone B within 5 m with LinkUp open in the foreground.
   - Within ~5–15 s, Phone A connects over BLE and transmits the 126-byte `HEATMAP` frame to Phone B.
   - **Verify on Phone B:**
     - Zone 0 turns red (level 4) on the Nibiru map.
     - Legend updates from `No crowd data yet` to `Updated just now` (or `Updated X min ago`).
     - In the exported LOG-v1 JSONL, confirm `bcast_verify` with `ok: true` and `deliver` + `relay_enqueue`. The
       export lives in **Settings → Developer → "Export log (.jsonl)"** (`ios/LinkUp/Views/DeveloperView.swift`,
       DEBUG builds only — the Settings "Developer" row is inside `#if DEBUG`), not a top-level "Export logs" item.
       The relay hop is recorded as **`hop_trace`** (an array of hop hex), there is no `hop_count` key in LOG-v1, so
       grep for `hop_trace` and expect one entry for the direct A → B delivery.
4. **2nd-hop relay (optional, Phone C in Airplane Mode + BT ON):**
   - Move Phone A out of range, bring Phone B near Phone C (also Airplane Mode + BT ON).
   - Phone C receives the hop-1 frame from Phone B, verifies the signature, and displays the same heatmap.
5. **Re-emit (90 s) & Expiry (300 s):**
   - Update zone 0 on the server (e.g. `level: 1`). After ≥ 90 s, Phone A fetches the new snapshot and rebroadcasts to Phone B → zone 0 updates to green (level 1).
   - Turn Phone A off / disconnect internet; after > 5 min (300 s) past `snapshot_at`, Phone B's zones revert to unknown gray (`No data`).

## Automated Local Verification (No Live Host Required)

### 1. Server + frame contract — **VERIFIED** (owner: teodor-mistral, server/local host)

`server/heatmap/verify_local_e2e.mjs` starts the shipped entry point `node server/heatmap/server.mjs` on a
free loopback port with `server/heatmap/fixtures/org_keys.test.json` and walks the whole chain through the
same modules the phones run (`core/heatmap/heatmap.mjs`, including the BLE path `relayHeatmapFrame` →
`decodeHeatmapFrame` / `HeatmapClientStore.applyFrame`). One command, exit code 0 = every step passed:

```bash
node server/heatmap/verify_local_e2e.mjs
```

Evidence, re-run 2026-12-13 05:12 UTC on `main@6dd666f` (node v22.23.4, linux/x64) — the same script, now
including the HEAT-GRID v2 steps 13/14 that landed with `feat/heat-grid-server`:

```text
PASS  1 GET /health                                        200 zone_count=32 key_id=1 reemit_sec=2
PASS  2 POST /crowd rejects a bad signature                400 bad_signature
PASS  3 POST /crowd accepts 3 signed uplinks (zone 0, level 3) 3x 204 from 198.51.1.10,198.51.2.10,198.51.3.10
PASS  4 POST /crowd rate-limits one install (60 s)         429 rate_limited
PASS  5 GET /heatmap returns the signed snapshot           200 frame=126 B snapshot_at=1797138693 (252 hex chars) reemit_sec=2 == /health
PASS  6 frame verifies as the phones verify it             ok key_id=1 kind=0x06 zone0=3 msg_id=6add6d2cf6bc3b27 src_id=21fe31dfa154a261
PASS  7 hop-1 and hop-2 relay stay verifiable (the BLE path) hop1=e6bfc50918b390e1 hop2=+09070ac2f66f19b9 bytes=134/142 hop3 refused
PASS  8 an offline phone applies the relayed frame         applied zone0=3 hop=1; replay ignored (not_newer)
PASS  9 an empty org_keys.json (Release, AUDIT-1) rejects the frame dropped with unknown_key_id, as AUDIT-1 predicts
PASS  10 the snapshot is cached for reemit_sec, then re-signed cached within 2s, new msg_id=51ad66ff8f19b5cd snapshot_at=1797138695
PASS  11 the frame expires after ttl_sec=300               valid at snapshot_at+300, expired at +301
PASS  12 POST /organizer overrides a zone in the next snapshot 403 without bearer; zone0 3 -> 4 immediately (cache invalidated)
PASS  13 HEAT_GRID unset: /grid is an unknown path         404 not_found on GET and POST /grid; /health has no grid fields
PASS  14 HEAT_GRID=1: 3 v2 uplinks -> GET /grid region frame 204 x3 then 429; 200 cell=239070057917 level=3 bucket=0 frame=116 B ttl=300 reemit=2 grid_cell_count=1

14/14 steps passed on node 22.23.4 (linux/x64), server pid 1147823 closed
```

Shipped suites, same revision:

```text
$ node --test server/heatmap/server.test.mjs   # tests 41  pass 41  fail 0
$ node --test core/heatmap/heatmap.test.mjs    # tests 10  pass 10  fail 0
```

What this proves: upload `204`, `GET /heatmap` `200` with the exact 7-key body from
`docs/ops/UPLINK-API.md` §6.3, a **126 B** hop-0 frame that verifies against the org-key table, the same
frame still verifying after one and two BLE relays (134 B / 142 B, hop trace 1 and 2), a third relay
refused, an offline client store applying the relayed frame (and ignoring the replay), expiry at `ttl+1`,
the organizer override reaching the next snapshot with the cache invalidated, and both HEAT-GRID v2 states
(the `/grid` routes absent with `HEAT_GRID` unset, then present and signing a 116 B region frame with it on). What it does **not**
prove: a real BLE link, the map render, and the live host — those are the rows still PENDING in the status
table above.

Findings from the run:

- **`reemit_sec` divergence — FIXED in HEAT-REEMIT-FIELD (`fix/heat-reemit-effective`).** The first run of this
  script reported `[divergence: /health reemit_sec=2 vs body 90]`: `GET /heatmap` always returned the constant
  90 because `HeatmapAggregator.buildSignedSnapshot()` hardcoded `HEAT_CONSTANTS.reemitSec`, while `/health`
  reported the configured `HEAT_REEMIT_SEC`. The aggregator now takes `reemitSec` as an explicit argument (the
  server passes its effective value, the default stays 90), so step 5 asserts
  `reemit_sec == /health == HEAT_REEMIT_SEC` and prints no divergence. `reemit_sec` is envelope metadata and is
  **not** in the signed preimage (38 B header + payload), so `frame_hex`/`frame_b64` are byte-identical for the
  same inputs and the phones verify the frame unchanged. Nothing changed for the clients: they gate their fetch
  on `HeatConstants.reemitSec` (`ios/LinkUp/AppState.swift`) and there is no Kotlin reader of the field at all;
  iOS decodes `reemit_sec` into `HeatmapSync`/`HeatmapResponse` but never acts on it, so the new value is inert
  on device.

### 2. iOS simulator chain — **PENDING** (owner: ania-gemini)

The harness and the script already exist; only a Mac with the simulator is missing:

```bash
chmod +x server/heatmap/verify_ios_e2e.sh
IOS_SIM_UDID=B027CAD2-D3E9-48E1-8885-EA895050D8B3 ./server/heatmap/verify_ios_e2e.sh
```

It starts its own `server.mjs`, seeds the same 3 `/24` uplinks, and runs
`LinkUpTests/FieldHeatmapEndToEndTests` against it (`TEST_RUNNER_LINKUP_HEAT_TEST_URL`). Paste the
`xcodebuild` result next to this line.

### 3. Android chain — **PENDING** (owner: rares-gemini)

`android/app/src/test/.../MockHeatmapSyncService.kt` never opens a socket, so the Android half needs the real
`HttpUplinkService` pointed at a local server. Either:

1. JVM/Robolectric test that reads `UplinkConfig.baseUrl` — start the server with
   `HEAT_PORT=18787 HEAT_ORG_KEYS_PATH=server/heatmap/fixtures/org_keys.test.json node server/heatmap/server.mjs`
   and assert `postCrowd` → `204`, `fetchHeatmap` → a 126 B frame that `HeatmapCodec`/`HeatmapProtocol`
   verifies with key_id 1 and `zone0 == 3`; or
2. on-device debug build with the server on the laptop's LAN IP, then the same `bcast_verify{ok:true}` line
   in the exported LOG-v1 JSONL as step 3 below.

Paste the run URL / test output next to this line.

### 4. Live host — **BLOCKED** (operator)

When `GET https://linkup.zuik.us.to/health` returns `200`, re-run §1 against the live base URL, then steps
1–5 with two phones. For the live host also re-check the Release key provisioning (AUDIT-1): a Release build
with the empty `org_keys.json` drops the live frame with `unknown_key_id` until the lead provisions the
deployed server's public key (step 9 above shows exactly that drop).
