# LinkUp iOS UI Reference (`main @ 13f652f`)

Pixel, layout, typography, and color specification for the LinkUp iOS SwiftUI app (reference PNGs captured on a physical **iPhone 15 Pro Max** at `main @ 13f652f` in **iOS Dark Mode**, iOS 26/SwiftUI adaptive semantic palette). SwiftUI uses semantic system colors (`Color(.systemBackground)`, `Color(.secondarySystemBackground)`), so both Light Mode and Dark Mode hex tokens are listed below for Android Material 3 parity.

---

## 1. Screenshot Index (`docs/ui-ref/ios/`)

All 7 PNGs sit beside this README and correspond to real iPhone 15 Pro Max captures at `main @ 13f652f` (live state: 2 paired friends `Ania` & `SM-A366B`, passive HLL `~296` / `~605`, 560 `LOG-v1` events):

| File | SwiftUI View | Entry Path | What It Shows |
|---|---|---|---|
| `radar.png` | `RadarView` | Tab 1 (`Radar`) | Top status strip (Airplane-Mode BLE pill + HLL nearby pill + identity line), `300 pt` concentric RSSI radar (`5m/12m/25m`) with rotating compass crosshairs, and Nearby Peers cards / scanning empty state. |
| `messages.png` | `MessagesView` | Tab 2 (`Messages`) | Either the empty state (`Scan QR` + `My QR` CTAs) or the `.insetGrouped` `Paired Friends` list with live distance pills (`1.4 m`), last message preview, and timestamps. |
| `messages_compose.png` | `FriendChatView` | Tap a friend in `Messages` | Outgoing/incoming chat bubbles, monospaced **Hop Trace** (`Alex → b2b2b2b2 → me`), delivery receipt checkmark/clock + return trace, and bottom composer bar with live `0/280 B` UTF-8 byte counter. |
| `stages.png` | `BroadcastsView` | Tab 3 (`Stages`) | `.insetGrouped` list with `Live Stages` cards (act, next act, queue minutes, 4-bar organizer crowd meter `0–4` alongside `~N HLL` blue pill) and `Signed Organizer Broadcasts` (`Ed25519 Verified` green badge + Hop Trace). |
| `qr_my.png` | `QRPairingSheet` | `My QR` (`Messages`) or `Org Key` (`Stages`) | Native `Form` sheet (`Pair & Keys`): `210×210 pt` crisp QR code, monospaced `linkup://pair` URI, `Copy Pairing URI`, Display Name editor (`1–32 UTF-8 bytes`), `Scan QR Code with Camera` row, and manual URI paste/import. |
| `qr_scan.png` | `QRScannerView` | `Scan QR` (`Radar`, `Messages`, `Stages`) | Full-bleed offline `AVFoundation` camera viewfinder (`240×240 pt` white reticle, `100% Offline` + `Paste URI` pills) or Simulator/Permission `Camera Unavailable` + `Paste LinkUp URI` fallback cards, plus top floating green/red toast banner. |
| `logs.png` | `EventLogSheet` | Top-left `Logs` icon on `Radar` | Hidden-by-default `Form` sheet (`Event Log`) containing Gate 2 `LOG-v1` telemetry (`Device ID`, `Events`, `File Size / 5 MB ring`), `Export log (.jsonl)` primary button, and destructive `Clear log` button. |

---

## 2. Root Tab Bar Order & Icons (`LinkUpApp.swift`)

Exact `TabView` order (3 tabs total, bottom tab bar):

| Position | Label | SwiftUI SF Symbol | Root View | Suggested Material Icon |
|---:|---|---|---|---|
| 1 | `Radar` | `dot.radiowaves.left.and.right` | `RadarView` | `Radar` / `Sensors` |
| 2 | `Messages` | `message.fill` | `MessagesView` | `ChatBubble` / `Message` |
| 3 | `Stages` | `megaphone.fill` | `BroadcastsView` | `Campaign` |

---

## 3. Design Tokens (iOS Semantic Palette → Android Parity)

### 3.1 Colors & Opacities

| Token / SwiftUI Usage | Light Mode Hex | Dark Mode Hex (PNGs) | Where Used |
|---|---|---|---|
| `Color(.systemBackground)` | `#FFFFFF` | `#000000` | Screen canvas (`RadarView`, `Messages`, `Stages`, `FriendChatView` composer) |
| `Color(.secondarySystemBackground)` / `.insetGrouped` | `#F2F2F7` | `#1C1C1E` | Cards (`radarScope`, `peerRow`, empty-state cards, stage cards, `EventLogSheet`, `QRPairingSheet`) |
| `Color.accentColor` / `.tint` / `.blue` | `#007AFF` | `#0A84FF` | Primary buttons (`.borderedProminent`), outgoing chat bubbles, center radar dot, compass arrow, HLL pills (`0.12` / `0.14` bg), relayed Hop Trace on Radar |
| `Color.green` | `#34C759` | `#30D158` | BLE Active icon & pill (`0.14` bg), `Paired` dot & pill (`0.15` bg), nearby friend distance pill (`0.15` bg), delivered receipt checkmark, `Ed25519 Verified` badge (`0.16` bg), success toast (`0.95` bg), crowd levels `0–1` |
| `Color.yellow` | `#FFCC00` | `#FFD60A` | Organizer crowd meter level `2` (`Moderate`) |
| `Color.orange` | `#FF9500` | `#FF9F0A` | BLE Off/Starting icon & pill (`0.14` bg), unpaired peer dot on Radar, queue `>= 15m` warning text, camera permission icon, crowd level `3` (`Busy`) |
| `Color.red` | `#FF3B30` | `#FF453A` | Compass `N` marker, `> 280 B` composer counter, error banners & error toast (`0.95` bg), destructive `Clear log`, crowd level `4` (`Packed`) |
| `Color.primary` | `#000000` | `#FFFFFF` | Primary titles, body text, incoming bubble text |
| `.secondary` (`secondaryLabel`) | `#3C3C43` @ `60%` | `#EBEBF5` @ `60%` | Subtitles, timestamps, RSSI dBm, Hop Trace captions, inactive crowd bars (`0.20` opacity) |
| `.tertiary` (`tertiaryLabel`) | `#3C3C43` @ `30%` | `#EBEBF5` @ `30%` | Secondary empty-state helper hints |
| `.ultraThinMaterial` | Translucent light blur | Translucent dark blur | Radar compass pill, peer blip name capsules, camera prompt capsule |

### 3.2 Typography (iOS Dynamic Type Large / Default)

| SwiftUI Style | Point / `sp` Equivalent | Weight | Usage |
|---|---:|---|---|
| Navigation Title (large / inline) | `34 pt` (large) / `17 pt` (inline) | Bold / Semibold | Tab titles (`Radar`, `Messages`, `Stages & Alerts`) use default large title; `FriendChatView` & sheets use `.inline` |
| `.title2` | `22 pt` | Regular | Empty-state radar icon, composer send icon (`arrow.up.circle.fill`) |
| `.title3.weight(.semibold)` | `20 pt` | Semibold | `No Paired Friends Yet` title, toast icon (`.title3`) |
| `.headline` | `17 pt` | Semibold | Section headers (`Nearby Peers (N)`), friend name, stage name, fallback card titles |
| `.body` | `17 pt` | Regular | Chat bubble text, organizer alert body |
| `.subheadline` | `15 pt` | Regular / Semibold | Peer name, distance readout (`.monospacedDigit().semibold`), `Now: <act>`, toast message, empty-state copy |
| `.caption` | `12 pt` | Regular / Medium / Semibold | Status pills, `Me:` / `ID` strip, banners, `Next: <act>`, queue time, monospaced URI inputs & `EventLogSheet` `Device ID` |
| `.caption2` | `11 pt` | Regular / Medium / Semibold / Bold | `Paired` pill, `~N HLL` pill, `Ed25519 Verified` pill, `Org: Busy (3/4)`, Hop Trace (`monospaced()`), byte counter (`monospacedDigit()`), timestamps, compass `N/S/E/W` |
| Fixed sizes | `9 pt` mono / `10 pt` semibold / `36 pt` / `48 pt` | — | Radar ring labels (`5m/12m/25m`), radar blip pill labels, camera fallback icons, Messages empty-state QR icon |

### 3.3 Corner Radii & Spacing

| Element | Corner Radius | Padding / Spacing |
|---|---:|---|
| Radar scope card (`radarScope`) | `20 pt` | `height: 300 pt`, vertical pad `6 pt` |
| Camera viewfinder reticle | `20 pt` | `240×240 pt`, `3 pt` white (`0.9` alpha) stroke |
| Chat bubbles | `16 pt` | `horizontal: 12 pt`, `vertical: 8 pt`, `minLength: 40 pt` opposite spacer |
| QR fallback / manual URI cards | `16 pt` | `16–18 pt` inner padding, `20 pt` stack spacing |
| Peer list cards, empty-state radar card, floating toast | `14 pt` | `12 pt` padding (`14 pt` H / `12 pt` V on toast) |
| QR code white frame (`QRPairingSheet`) | `12 pt` | `210×210 pt` image + `10 pt` white padding |
| Crowd meter bars (4 segments) | `2 pt` | `10×8 pt` each, `4 pt` spacing |
| Status & metadata chips | `Capsule` (full pill) | `6–10 pt` H, `2–6 pt` V |
| Screen outer padding (`RadarView`) | — | `16 pt` (SwiftUI default `.padding()`), `16 pt` vertical section spacing |

---

## 4. Screen-by-Screen & Sheet Layout Spec

### 4.1 Radar (`radar.png` — `RadarView`)
- **Navigation Title:** `Radar` (large)
- **Toolbar (Top-Left `ToolbarItemGroup`):**
  1. `Scan QR` (`qrcode.viewfinder`) → opens `QRScannerView`
  2. `Logs` (`doc.text`) → refreshes stats & opens `EventLogSheet`
- **Toolbar (Top-Right):** Compact `Capsule` (`.ultraThinMaterial`, `8 pt` H / `4 pt` V) containing `location.north.fill` (tinted, rotated `-headingDegrees`) + bold `.caption.monospacedDigit()` cardinal (`N`/`NE`/`E`/`SE`/`S`/`SW`/`W`/`NW`).
- **Body (`ScrollView` → `VStack(spacing: 16)` + `16 pt` padding):**
  1. **Status Header (`VStack(spacing: 8)`):**
     - Row 1 (`HStack`): Left pill — `airplane` (green) + `"Airplane-Mode BLE Active"` when powered on, or `antenna.radiowaves.left.and.right.slash` (orange) + `bleStatusText` when off (`0.14` tint bg). Right pill — `person.3.fill` + `"~<N> nearby"` (`.blue` on `Color.blue.opacity(0.14)`).
     - Row 2 (`HStack`, `.caption`, `.secondary`): Left `"Me: <displayName>"`, Right `"ID <first 4 bytes hex>"` (`.monospaced()`).
  2. **Concentric Proximity Radar (`radarScope`, `300 pt` height, `20 pt` radius):**
     - 3 concentric circles (`0.33`, `0.66`, `1.0` of diameter) stroked `Color.accentColor.opacity(0.28)` (`1 pt`), labeled `5m`, `12m`, `25m` (`9 pt` mono).
     - Crosshair axes (`1 pt`, `accentColor.opacity(0.15)`) with `N` (`.red` bold) and `S`/`E`/`W` (`.secondary` bold), rotated by `-headingDegrees` (`0.2 s` easeOut).
     - Center `12×12 pt` `accentColor` dot with `2 pt` white border.
     - Peer blips: `11×11 pt` circle (`green` if paired, `orange` if unpaired, `1.5 pt` white stroke) + `10 pt` semibold capsule label (`.ultraThinMaterial`). Max plotted radius `25.0 m`.
  3. **Nearby Peers Section (`VStack(spacing: 10)`):**
     - Header: `"Nearby Peers (<count>)"` (`.headline`) + `"<deg>° <cardinal>"` (`.caption.monospacedDigit()`, `.secondary`).
     - Empty state card (`14 pt` radius, `24 pt` V padding): `dot.radiowaves.left.and.right` (`.title2`), `"Scanning for LinkUp devices over Bluetooth…"`, helper line `"Keep the app in the foreground. Works with Airplane Mode ON and Bluetooth ON."`.
     - Peer row card (`14 pt` radius, `12 pt` padding): `10×10 pt` dot (`green` paired / `orange` unpaired), name (`.subheadline.semibold`) + optional green `Paired` capsule (`0.15` bg), single-line monospaced subtitle (`arrow.left.arrow.right` `"Direct BLE · <4B hex>"` OR blue `point.topleft.down.curvedto.point.bottomright.up` Hop Trace), trailing right stack with `"<X.X> m"` (`.subheadline.monospacedDigit().semibold`) and `"<RSSI> dBm"` (`.caption2.monospacedDigit()`).

### 4.2 Messages (`messages.png` — `MessagesView`)
- **Navigation Title:** `Messages` (large)
- **Toolbar (Top-Right `ToolbarItemGroup`):**
  1. `Scan QR` (`qrcode.viewfinder`) → `QRScannerView`
  2. `My QR` (`qrcode`) → `QRPairingSheet`
- **Empty State (when `pairedFriends.isEmpty`):**
  - Centered `VStack(spacing: 16)`: `qrcode.viewfinder` (`48 pt`, tinted), `"No Paired Friends Yet"` (`.title3.semibold`), helper copy (`.subheadline`, `.secondary`, `28 pt` H pad), optional red error `Label`, and `HStack(spacing: 12)` with `Scan QR` (`.borderedProminent`) and `My QR` (`.bordered`).
- **Populated State (`.insetGrouped` `List`):**
  - Optional top banner sections: green `checkmark.circle.fill` (`statusBanner`) or red `exclamationmark.triangle.fill` (`errorMessage`), `.caption`.
  - Section `"Paired Friends"`: `NavigationLink` rows (`2 pt` V padding) showing friend `displayName` (`.headline`), optional green distance capsule (`"%.1f m"`, `0.15` bg) if currently nearby on BLE, trailing time of last message (`.caption2`), and 1-line last message preview (`.subheadline`, `.secondary`) or `"ID: <4B hex> · Tap to chat"` (`.caption.monospaced()`).

### 4.3 Chat Thread & Composer (`messages_compose.png` — `FriendChatView`)
- **Navigation Title:** `<friend.displayName>` (`.inline`)
- **Message List (`ScrollView` → `LazyVStack(spacing: 10)` + `16 pt` padding):**
  - Outgoing (right-aligned, `minLength: 40 pt` left spacer): `accentColor` `16 pt` rounded bubble, white `.body` text. Below bubble (`.caption2.monospaced()`, `.secondary`):
    - Delivered: green `checkmark.circle.fill` + `"Delivered · <friend> → <relays> → me"`
    - Queued: secondary `clock` + `"Queued for BLE relay (max 2 hops)"`
  - Incoming (left-aligned, `minLength: 40 pt` right spacer): `secondarySystemBackground` `16 pt` rounded bubble, `.primary` `.body` text. Below bubble: `point.topleft.down.curvedto.point.bottomright.up` + Hop Trace (`"<sender> → <relays> → me"`, `.caption2.monospaced()`, `.secondary`).
- **Bottom Composer (`Divider` + `VStack(spacing: 4)`, `16 pt` H / `8 pt` V, `systemBackground`):**
  - Row 1 (`HStack(spacing: 8)`): Multi-line `.roundedBorder` `TextField("Message <name>…", lineLimit: 1...4)` + `arrow.up.circle.fill` (`.title2`, disabled unless `1...280` UTF-8 bytes).
  - Row 2 (`HStack`): `"Hop Trace & delivery receipt enabled"` (`.caption2`, `.secondary`) + `"<N>/280 B"` (`.caption2.monospacedDigit()`, `.red` when `> 280`).

### 4.4 Stages & Alerts (`stages.png` — `BroadcastsView`)
- **Navigation Title:** `Stages & Alerts` (large)
- **Toolbar (Top-Right `ToolbarItemGroup`):**
  1. `Scan QR` (`qrcode.viewfinder`) → `QRScannerView`
  2. `Org Key` (`key.fill`) → `QRPairingSheet`
- **Body (`.insetGrouped` `List`):**
  - Optional top green `statusBanner` / red `errorMessage` sections.
  - **Section 1 — `Live Stages`:**
    - Header: `"Live Stages"` left + blue `waveform.path.ecg` `"Passive HLL: ~<N>"` (`.caption2.semibold`) right.
    - Stage card (`VStack(spacing: 8)`, `4 pt` V pad):
      - Top row: `stage` (`.headline`) + optional `clock` `"<N>m queue"` (`.caption.monospacedDigit().medium`, `.orange` if `>= 15`, else `.secondary`).
      - Middle: `"Now: <act>"` (`.subheadline.semibold`) + optional `"Next: <next>"` (`.caption`, `.secondary`).
      - Bottom row: 4-bar crowd meter (`10×8 pt` bars, `2 pt` radius; filled with `green`/`yellow`/`orange`/`red` for levels `0–1`/`2`/`3`/`4`, unfilled `secondary.opacity(0.2)`) + `"Org: <Quiet|Light|Moderate|Busy|Packed> (<level>/4)"` (`.caption2.medium`, `.secondary`), opposite a blue `person.3` `"~<HLL> HLL"` capsule (`Color.blue.opacity(0.12)`, `8 pt` H / `3 pt` V).
    - Footer: `"Organizer crowd level (0–4) is shown alongside the on-device HyperLogLog passive Bluetooth count."`
  - **Section 2 — `Signed Organizer Broadcasts`:**
    - Empty state: `"No verified broadcasts received yet."` + helper line.
    - Alert row (`VStack(spacing: 6)`, `4 pt` V pad):
      - Header row: Green `checkmark.seal.fill` `"Ed25519 Verified"` capsule (`0.16` bg, `7 pt` H / `3 pt` V) + `"<orgLabel> (#<keyId>)"` (`.caption2`, `.secondary`) + right-aligned time (`.caption2`).
      - Body: `alert.text` (`.body`).
      - Footer: `point.topleft.down.curvedto.point.bottomright.up` + `"<orgLabel> → <relays> → me"` (`.caption2.monospaced()`, `.secondary`).

### 4.5 Pair & Keys / My QR Sheet (`qr_my.png` — `QRPairingSheet`)
- **Navigation Title:** `Pair & Keys` (`.inline`), Top-Right `Done`.
- **Native `Form` with 3 sections:**
  1. `My LinkUp QR Code`: `210×210 pt` nearest-neighbor QR image on `10 pt` white `12 pt`-radius frame, selectable monospaced `linkup://pair?v=1&id=...&n=...` text (`.caption2`), `.bordered` `Copy Pairing URI` (`doc.on.doc`).
  2. `My Display Name (1–32 UTF-8 bytes)`: Inline `TextField` + `Save` button.
  3. `Import Friend or Organizer URI`: `Scan QR Code with Camera` (`qrcode.viewfinder`) button, multi-line monospaced URI `TextField`, `Paste` (`.bordered`) + `Import URI` (`.borderedProminent`) row, and inline green/red feedback `Label`.

### 4.6 Scan LinkUp QR Sheet (`qr_scan.png` — `QRScannerView`)
- **Navigation Title:** `Scan LinkUp QR` (`.inline`).
- **Toolbar:** Top-Left `Paste URI` / `Camera` toggle (when camera authorized); Top-Right `Done`.
- **Live Camera Mode:** Full-bleed `AVCaptureVideoPreviewLayer` (`.resizeAspectFill`) + centered `240×240 pt` white reticle (`20 pt` radius, `3 pt` stroke), `.ultraThinMaterial` prompt capsule (`"Point at a friend's LinkUp QR or Organizer Key QR"`), and bottom `100% Offline` (`airplane`, black `0.55` bg) + `Paste URI` (`doc.on.clipboard`, `.borderedProminent`) pills.
- **Fallback / Simulator / Permission Mode:** `ScrollView` with `16 pt`-radius `secondarySystemBackground` status card (`Camera Unavailable` / `Camera Permission Needed` with `Open Settings` / `Manual Offline URI Entry`) + `Paste LinkUp URI` card (`TextField`, `Paste`, `Apply URI`).
- **Floating Top Toast Overlay:** `14 pt` radius, `Color.green.opacity(0.95)` on success (auto-dismisses after `0.85 s`) or `Color.red.opacity(0.95)` on error with dismiss `xmark` button.

### 4.7 Event Log Sheet (`logs.png` — `EventLogSheet`)
- **Navigation Title:** `Event Log` (`.inline`), Top-Right `Done`.
- **Native `Form` with 2 sections:**
  1. `Gate 2 Event Log (LOG-v1)`: `LabeledContent` rows for `Device ID` (`.caption.monospaced()`), `Events` (line count), and `File Size` (`"<formatted> / 5 MB ring"`).
  2. Actions: Full-width `.borderedProminent` `ShareLink` (`square.and.arrow.up` `"Export log (.jsonl)"`), full-width destructive `Clear log` (`trash`), optional green `"Event log cleared."` confirmation, and footer `"100% offline export via Files, AirDrop, or USB. No network upload."`.

---

## 5. What Is Hidden by Default (Critical for Android Parity)

To keep the festival UI clean and scannable on stage, Android **MUST** match these decluttering rules:

1. **All Debug & Gate 2 Logging Hidden in a Dedicated Sheet (`EventLogSheet`):**
   - `Device ID` full hex, `Events` count, `File Size / 5 MB ring`, `Export log (.jsonl)`, and `Clear log` live **strictly** inside the modal `Event Log` sheet opened from Radar's top-left `Logs` (`doc.text`) icon.
   - **Never** render raw JSONL lines, BLE connection state dumps, MTU logs, or export buttons on the `Radar`, `Messages`, or `Stages` main tabs.
2. **Compact Single-Line Status Pills Instead of Verbose Metadata:**
   - BLE state is a single capsule (`Airplane-Mode BLE Active` / `Bluetooth Off`), passive HLL is a single capsule (`~N nearby` / `~N HLL`), pairing status is a `Paired` capsule + green/orange dot, verification is an `Ed25519 Verified` capsule, organizer crowd is a 4-bar meter + `Org: <Label> (X/4)`, and Hop Trace is a single monospaced line (`Alex → b2b2b2b2 → me`).
   - Only the first 4 bytes of `user_id` (`a1a1a1a1`) appear in main-tab identity/fallback labels—never raw 16-char or 64-char hex strings on main tabs.
3. **Strict Paired-Friends-Only Messaging & Clean Empty-State CTAs:**
   - Unpaired nearby LinkUp phones appear on `Radar` (orange dot, usable as relays) but are **never** shown in `Messages`.
   - When no friends are paired, `Messages` shows a single centered empty state with `Scan QR` and `My QR` buttons rather than an empty list or debug placeholder.
4. **Transient Inline Banners / Toasts Instead of Persistent Alert Chrome:**
   - QR import success/error feedback uses a single compact `.caption` banner section (green/red) or the floating top toast in `QRScannerView`, never blocking system alert dialogs that interrupt live scanning or stage demos.
