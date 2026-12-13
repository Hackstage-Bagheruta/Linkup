# FIELD-HEATMAP (54de9dae) — 2-Phone Field Verification Checklist

Verifies the full crowd heatmap chain: **Online Phone A (internet + opt-in) → `linkup.zuik.us.to` (`POST /crowd`, `GET /heatmap`) → signed `BCAST 0x06` frame (126 B) → BLE rebroadcast → Offline Phone B (Airplane Mode + Bluetooth ON) verifies and renders the heatmap on the map**.

## Preconditions (Check First)

1. **Live server deployed (`deploy/uplink/RUNBOOK.md`):**
   - Run `curl -i https://linkup.zuik.us.to/health` → must return `HTTP/2 200` with `{"ok":true,"service":"linkup-uplink","zone_count":32,...}`.
   - *Current status:* **BLOCKED on operator deploy** (`GET https://linkup.zuik.us.to/health` returns `404` until `deploy/uplink/RUNBOOK.md` is executed on the host). Code and local `server/heatmap/server.mjs` harness are verified independently.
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

Run the end-to-end iOS simulator harness against a real local `server/heatmap/server.mjs`:

```bash
chmod +x server/heatmap/verify_ios_e2e.sh
IOS_SIM_UDID=B027CAD2-D3E9-48E1-8885-EA895050D8B3 ./server/heatmap/verify_ios_e2e.sh
```
