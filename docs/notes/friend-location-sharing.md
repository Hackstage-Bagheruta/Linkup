# Research & Design Note: Opt-In GPS Sharing for Local Friend Localization (`a56a4791` → `LOW-1` `1956db39`)

**Status:** Research & `SPEC_CHANGE` proposal only (no protocol or location-transmission code modified).
**Task:** `a56a4791` (protocol/design phase feeding `LOW-1` `1956db39` — *Friend direction arrow: point to the selected friend*).
**Contributors:** `cleo-gemini` (iOS/protocol design & codebase audit), `rares-gemini` (Android GPS/FGS/BLE feasibility input, `#1080`).

---

## 1. Executive Summary & Recommendation

LinkUp wire protocol v1.2 (`docs/SPEC.md`) carries **no location data**, **no user-to-user encryption**, and **no public keys in QR pairing**. Meanwhile, BLE RSSI alone cannot determine compass direction (only scalar proximity / "warmer–colder" with high multipath variance in dense festival crowds).

**Recommended architecture for `LOW-1`:**
1. **Direct, opt-in, application-layer AEAD-encrypted GPS frame (`type = 0x04`, `LOC`)** sent **exclusively** between mutually paired friends over a **1-hop direct BLE GATT `INBOX` write** (`max_hops = 0`, `hop_count = 0`, never broadcast, never relayed, never persisted to disk).
2. **Backward-compatible QR pairing key extension (`&pk=<base64url-32B X25519 pubkey>`)** so paired friends derive a pairwise symmetric key via `X25519 + HKDF-SHA256` and authenticate/encrypt every `LOC` payload with `AES-256-GCM` — using **zero new dependencies** (Apple `CryptoKit` on iOS 16+; bundled `BouncyCastle 1.79` + `javax.crypto` on Android API 26+). BLE GATT characteristics **remain unencrypted** at the link layer per `docs/SPEC.md` and `docs/notes/ble-pairing-disconnect.md`.
3. **Strict RSSI-only fallback ("warmer / colder")** whenever either friend has sharing OFF, has not paired with a `&pk=` key, lacks precise GPS (`accuracy > 25 m` or iOS Reduced Accuracy), is indoors/under a stage roof, or has a stale/expired fix (`> 60 s`).
4. **Foreground-only GPS** while the Finder view is open and the user's explicit sharing toggle is ON — **OFF by default**, zero background location permissions, zero coordinates in `LOG-v1` / `logcat` / `os_log` / `transportLogs`.

No wire or location-transmission code may be written until `alex-claude` explicitly approves the `SPEC_CHANGE` in Section 7.

---

## 2. Direct BLE GPS Sharing vs. RSSI-Only Direction

| Dimension | Direct BLE GPS Sharing (`LOC`, opt-in) | RSSI-Only Fallback (v1.2 baseline) |
| --- | --- | --- |
| **Direction / Bearing** | **True compass bearing** (`bearing(me → friend) - heading`) → Find My-style directional arrow | **None** — RSSI is omnidirectional scalar; only "warmer / colder" via movement |
| **Distance Accuracy (outdoors)** | **5–15 m** typical GPS+GNSS error (combined 2-phone CEP ≈ 7–20 m; good at 15–100 m) | **Very noisy** (±5–20 dB body-shadowing & crowd absorption → 3×–10× distance error) |
| **Close-range (< 10 m) & Indoors** | Degrades under steel stage roofs / tents; GPS jitter can flip arrow within < 10 m | **Better at < 5 m** ("Very close / right next to you") and works indoors |
| **Offline / Airplane Mode** | **100% offline** (GNSS receiver is passive; already proven in `OfflineGpsTracker.kt` & `FestivalMapView.swift`) | **100% offline** |
| **Privacy Risk** | **High if misdesigned** (precise coordinates); mitigated by default-OFF opt-in, pairwise AEAD, `max_hops = 0`, short TTL, zero logging | **Minimal** (no coordinates leave device) |
| **Battery Cost** | Moderate while Finder screen is open (active GNSS + BLE write every 3–5 s); **zero** when closed | Low (BLE scan already active) |
| **Wire / Pairing Impact** | Requires `SPEC_CHANGE`: new frame type `0x04` (`LOC`) + optional `&pk=` in QR pairing | None (uses existing `discoveredPeers` RSSI) |

**Hybrid UX decision:** Use **GPS bearing + distance** when *both* devices have a fresh (`≤ 60 s`) precise fix (`accuracy ≤ 25 m`) and are `≥ 8 m` apart; automatically switch to **"Nearby (< 10 m) — use RSSI signal"** at close range, and automatically fall back to **RSSI warmer/colder** ("Location off / unavailable") whenever GPS is off, stale, inaccurate, or unauthenticated.

---

## 3. Codebase Grounding & Identified Gaps

Verified against `main @ 3069480`:

| Subsystem | Current State (`file:line`) | Impact on `LOW-1` GPS Sharing |
| --- | --- | --- |
| **Wire Header** | 38-byte big-endian header (`docs/SPEC.md:108-124`, `FrameCodec.swift:274-286`, `FrameCodec.kt:152-166`); `type` assigned `0x01..0x03`, **`0x04..0xFF` free** (`FrameCodec.swift:5-9`, `BleSpec.kt:31-33`). Max frame `512 B`. | `type = 0x04` (`LOC`) fits cleanly; old clients drop unknown `type` (`FrameCodec.swift:326-328`, `FrameCodec.kt:195-196`). |
| **Direct-only routing** | `max_hops` is `0..2`; `canRelay` checks `hopCount < maxHops` (`RelayEngine.swift:323`, `RelayEngine.kt:279`). | `max_hops = 0` + `hop_count = 0` structurally prevents relaying. Still add an explicit `type != .loc` guard in relay enqueue so `LOC` is *never* buffered for forwarding. |
| **BLE Link Security** | `IDENTITY` & `INBOX` are strictly unencrypted (`LinkUpBLEManager.swift:289-300`, `LinkUpGattServer.kt:156-165`, `LinkUpGattClient.kt:397`). OS bonding triggers iOS `CBError 14` (`docs/notes/ble-pairing-disconnect.md`). | **Do NOT enable BLE link-layer encryption or GATT encrypted permissions.** Authenticate & encrypt `LOC` at the application layer. |
| **QR Pairing (CRITICAL GAP)** | `linkup://pair?v=1&id=<16hex>&n=<name>` (`docs/SPEC.md:223-244`, `IdentityCodec.swift:177-275`, `QrPayloadCodec.kt:30-115`). `PairedFriend` (`AppModels.swift:4-22`) & `PeerSessionRegistry.kt:63` store **no public key or shared secret**. | **Cannot authenticate or encrypt friend-only location without key material.** Must extend QR URI with optional `&pk=<base64url 32B X25519 pubkey>` (legacy v1 QRs without `pk` remain valid for chat/radar, but cannot enable GPS sharing until re-paired). |
| **Crypto Primitives** | iOS: `CryptoKit` (`OrganizerKeyStore.swift:1`) + `SecRandomCopyBytes` (`AppState.swift:628`). Android: `org.bouncycastle:bcprov-jdk18on:1.79` (`android/app/build.gradle.kts:49`) + `javax.crypto` (`minSdk = 26`). | Both platforms natively support **X25519 + HKDF-SHA256 + AES-256-GCM** with **zero new dependencies**. |
| **BLE GATT MTU & Chunking** | `ChunkCodec` supports up to `512 B` frames over `23..247 B` MTU (`ChunkCodec.swift:11-59`; Android requests `185 B`). | Total `LOC` frame = `38 B header + 44 B AEAD payload = 82 B`: fits in **1 GATT write** at MTU ≥ 89, or **6 chunks** worst-case at MTU 23 (`ceil(82 / 16) = 6`). |
| **Logging (`LOG-v1` & Debug)** | `EventLogger.swift:5-62`, `LogV1.kt:15-50`, `tools/gate2_check.py:11-26` log metadata only (12 fixed keys, no payload). `LinkUpBleService.kt:617-618` logs decoded `MSG` text to `Log.i` + `transportLogs`. | `LOC` handler must **never** pass coordinates to `EventLogger`/`LogV1`, `Log.*`, `os_log`/`print`, `transportLogs`, or error strings. |

---

## 4. Proposed Wire Contract, Cryptography & Payload

### 4.1 QR Pairing Extension (Backward-Compatible)
Extend `linkup://pair` (`docs/SPEC.md §8`):
```
linkup://pair?v=1&id=<16-hex-user_id>&n=<RFC3986-display_name>&pk=<43-char-base64url-no-pad-X25519-pubkey>
```
- Each device generates a persistent 32-byte X25519 keypair stored in iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) / Android EncryptedSharedPreferences or Android Keystore-wrapped preference.
- `pk` is **optional** for `v=1` compatibility:
  - Existing v1 scanners ignore unknown query parameters or can parse `pk` when upgraded.
  - Friends paired **with** `pk` store `peerPublicKey: Data (32 B)` in `PairedFriend` / `PairedFriendRecord`.
  - Friends paired **without** `pk` cannot send/receive `LOC` frames (UI explains: *"Re-pair via QR to enable private direction sharing"*).
- **Pairwise symmetric key derivation (deterministic on both peers):**
  ```
  shared_secret = X25519(my_priv, peer_pub)                          // 32 B
  salt          = min_lex(my_user_id, peer_user_id) || max_lex(my_user_id, peer_user_id)  // 16 B
  info          = "linkup-loc-v1" || sender_user_id || recipient_user_id                  // 29 B (directional!)
  K_send        = HKDF-SHA256(ikm = shared_secret, salt = salt, info = info, L = 32)      // 32 B AES-256 key
  ```
  Using directional `info` (`sender_id || recipient_id`) guarantees each direction has a distinct key, eliminating nonce-collision risk between peers.

### 4.2 Frame Header (`type = 0x04`, `LOC`)
Reuses the exact 38-byte v1.2 header (`docs/SPEC.md §5.1`):
- `version = 0x01`
- `type = 0x04` (`LOC`)
- `flags = 0x00` (`NEEDS_RECEIPT` MUST be `0`; receivers MUST NOT emit `RECEIPT` for `LOC`)
- `hop_count = 0x00` (receivers MUST **drop** any `LOC` frame with `hop_count != 0`)
- `max_hops = 0x00` (receivers MUST **drop** any `LOC` frame with `max_hops != 0`; relays MUST **never** enqueue `LOC`)
- `msg_id`: 8-byte CSPRNG random ID (unique per transmission)
- `created_at`: `u32` BE Unix seconds when fix was captured
- `ttl_sec`: `u16` BE, MUST be in `1..60` (default **`30` s**; receivers MUST drop if `ttl_sec == 0` or `ttl_sec > 60`)
- `src_id`: sender 8-byte `user_id` (MUST be a paired friend with `peerPublicKey` AND active consent)
- `dst_id`: recipient 8-byte `user_id` (MUST equal receiver's `ownUserId`; MUST NOT be `BROADCAST_ID` `ff*8`)
- `payload_len`: `u16` BE = **`44`** bytes (`12 B nonce + 16 B ciphertext + 16 B GCM tag`)
- `hop_trace`: **0 bytes** (`hop_count == 0`)

Total wire size: **`38 + 44 = 82` bytes** (well under `MAX_FRAME_SIZE = 512`).

### 4.3 Plaintext & AEAD Payload (`44` bytes on wire)

**Plaintext (`16` bytes, big-endian):**

| Offset | Type | Field | Description |
| --- | --- | --- | --- |
| `0` | `i32` BE | `lat_e5` or `lat_e7` | Latitude in `1e-5` deg (~1.1 m resolution; quantized to 5 decimals) **or** `1e-7` deg rounded to `1e-5` (`±900_000_000` range). **Recommendation:** `i32` `lat_e7` quantized to nearest `100` (`~1.1 m`) so math matches standard GPS `1e7` units while avoiding sub-meter false precision. `0` when `FLAG_STOP` is set. |
| `4` | `i32` BE | `lon_e7` | Longitude in `1e-7` deg (quantized to nearest `100`), range `[-180_000_0000, +180_000_0000]`. `0` when `FLAG_STOP` is set. |
| `8` | `u16` BE | `accuracy_dm` | Horizontal accuracy in decimeters (`0..65535` → `0..6553.5 m`; e.g., `125` = `12.5 m`). |
| `10` | `u32` BE | `seq` | Monotonic per-peer counter (starts at `1` per sharing session or persisted counter; receiver rejects `seq <= last_seq_from_peer` for same session to prevent replay/reordering). |
| `14` | `u8` | `loc_flags` | Bit `0` (`0x01`): `FLAG_STOP` (sharing disabled / revoke — receiver MUST immediately erase cached location for `src_id`). Bits `1..7`: `0`. |
| `15` | `u8` | `reserved` | `0x00`. |

**Encryption (AES-256-GCM):**
- `nonce` (`12 B`): CSPRNG random per frame (or `4 B session_salt || 8 B counter` — CSPRNG `12 B` is safe up to `2^32` frames/key; at 1 frame/3 s, `100 hours` = `120,000` frames, collision probability `< 2^-62`).
- `AAD` (`38 B`): the exact 38-byte frame header (`version..payload_len`), binding `src_id`, `dst_id`, `msg_id`, `created_at`, `ttl_sec`, `max_hops=0`, and `type=0x04` against tampering or rerouting.
- Wire payload: `nonce (12 B) || ciphertext (16 B) || gcm_tag (16 B)` = **`44 B`**.
- Decryption failure (bad tag, unknown `src_id`, missing `pk`) → **silent drop**, zero coordinate logging.

---

## 5. Update Cadence, Delivery, Stale-Data Behavior & Battery

### 5.1 Cadence & Battery Budget
- **Trigger:** GPS location updates run **only** when (a) the user has toggled sharing **ON** for the selected friend (or active Finder session) **and** (b) the app is in the **foreground**.
- **Sampling cadence:** `minTime = 3 s` (configurable `2–5 s`), `minDistance = 2 m` (heartbeat resend every `10 s` if stationary so the friend's freshness indicator stays green).
- **Auto-stop:** Immediately stop GPS updates and BLE `LOC` sends on:
  - Toggle OFF or friend unpaired (send one best-effort `FLAG_STOP` frame with zeroed coords if peer is currently reachable, then purge local state).
  - App enters background (`scenePhase != .active` on iOS; `onStop()` on Android).
  - Session auto-timeout (default **15 minutes** inactivity cap with a visible countdown, renewable with one tap) so a forgotten toggle cannot drain battery or keep sharing indefinitely.
- **BLE transport:** Do **not** hold a permanent GATT connection solely for `LOC`; reuse LinkUp's existing Central-to-`INBOX` write path, bypassing the 10 s general relay cooldown only while Finder is actively open for that specific `friend.id` (rate-limited to at most 1 `LOC` write per `3 s` per peer). Never store `LOC` in the multi-hop `RelayEngine` queue; hold at most **1 latest-only slot** per active peer in memory (overwriting any unsent older fix).

### 5.2 Stale-Data, Expiry & Clock-Skew Handling
- **Reception clock-skew check:** Same `±300 s` window as `SPEC.md:168`, tightened for freshness: drop if `created_at + ttl_sec < now` (or `now - receivedAt > ttl_sec` using monotonic local elapsed time after receipt so minor clock skew between two offline phones doesn't falsely expire a fresh direct fix!).
  - **Key offline insight:** Two phones in Airplane Mode can have 5–30 s clock drift. Use `created_at` for header validation/replay bounds, and compute **UI freshness age** from **local monotonic receipt time** (`now_monotonic - received_monotonic`) capped at `ttl_sec = 30 s` hard expiry if no new packet arrives.
- **UI Freshness States:**
  - **0–15 s (`Fresh`)**: Solid directional arrow + live distance (`e.g. 42 m • ±8 m`).
  - **15–60 s (`Aging`)**: Dimmed arrow + `"Last seen 32s ago"`.
  - **> 60 s or `FLAG_STOP` (`Expired / Revoked`)**: Purge cached coordinates from memory; hide arrow; display `"Location unknown"` + RSSI proximity badge (`"Signal: Nearby / Far"`).
- **Accuracy gate:** If sender's `accuracy_dm > 250` (`> 25 m`) or receiver's own `accuracy > 25 m` or distance `< 8 m`, hide the GPS arrow and show `"Signal nearby — move outdoors for arrow"` / RSSI warmer-colder.

---

## 6. Threat Model, Consent UX, Logging Hygiene & Platform Permissions

### 6.1 Threat Model & Mitigations

| Threat | Mitigation |
| --- | --- |
| **Passive BLE eavesdropper** captures `INBOX` writes | Payload is AES-256-GCM encrypted under pairwise `X25519 + HKDF-SHA256` key (`K_send`); eavesdropper sees only 44 B ciphertext. |
| **Unpaired stranger / spoofing `src_id`** | Receiver drops any `LOC` from unpaired `src_id` or missing `peerPublicKey`, and verifies AES-GCM tag bound to 38 B header AAD (`src_id`, `dst_id`, `type`, `max_hops=0`). |
| **Multi-hop relay / crowd leakage** | `max_hops = 0`, `hop_count = 0`, `dst_id != BROADCAST_ID`; relays hard-drop `type == 0x04`; never placed in `RelayEngine` relay queue. |
| **Replay of old location** | Receiver checks `seq > last_seq` (per-peer monotonic) and `ttl_sec ≤ 60` + `created_at` skew check. |
| **Stalking / forgotten sharing** | **OFF by default**; explicit per-friend / session opt-in; foreground-only; **15 min auto-expiry**; instant revoke (`FLAG_STOP`) on toggle-off or unpair. |
| **Coordinate leakage in logs / exports / disk** | Never write `lat`/`lon` to `LOG-v1` (`EventLogger.swift` / `LogV1.kt`), `Log.*`/`logcat`, `os_log`/`print`, `transportLogs`, `UserDefaults`/`SharedPreferences`, or `dedup-seen-set`. Peer locations live strictly in volatile RAM and are wiped on expiry/unpair/background. |

### 6.2 Consent UX Contract
1. **Default state:** Location sharing is **OFF** globally and for every friend on fresh install and after app restart.
2. **Activation:** User opens a paired friend's Finder view (or friend detail) and explicitly taps **"Share my location with [Friend] (15 min)"**.
3. **Active banner:** Persistent high-contrast pill while active (`"Sharing location with Alex • 12m left [Stop]"`).
4. **Immediate Stop:** Tapping `[Stop]`, leaving the app (background), or unpairing immediately halts GNSS polling, sends best-effort `FLAG_STOP`, and clears local/remote display.
5. **Unidirectional allowed:** Friend A can share with Friend B without forcing B to share back (B sees A's arrow once B has own GPS + compass; A sees `"Location not shared"` for B).

### 6.3 Logging & Diagnostics Redaction Rules (Mandatory)
- **`LOG-v1` (`EventLogger.swift`, `LogV1.kt`):** Either omit `LOC` frames from `LOG-v1` or log only frame-level metadata (`ev: "tx_frame"/"rx_frame"/"deliver"/"drop"`, `type: "LOC"`, `msg_id`, `hop: 0`, `bytes: 82`) with **zero coordinates, zero accuracy, zero plaintext**.
- **Debug/UI logs:** Do **not** append `LOC` payload details to `LinkUpBleService.transportLogs`, `Log.i("LinkUpBle", ...)`, or `LinkUpBLEManager.onLog`.
- **Unit test gate (required in `LOW-1`):** Automated test asserting that after sending and receiving a `LOC` frame with sentinel coordinates (e.g., `44.426800, 26.102500`), neither the `LOG-v1` JSONL file nor in-memory diagnostic logs contain any substring of those coordinates.

### 6.4 iOS & Android Permission / Background Limitations

| Platform | Permissions & APIs | Hard OS Constraints & Design Rules |
| --- | --- | --- |
| **iOS (16.0+)** | `NSLocationWhenInUseUsageDescription` already declared (`ios/project.yml:32`). Uses `CLLocationManager` (`kCLLocationAccuracyNearestTenMeters`, `distanceFilter = 2.0`) + `CLHeading` (`HeadingMonitor` in `AppState.swift:12-38`). | • **No `UIBackgroundModes`** (`location` / `bluetooth-*`) declared — foreground-only.<br>• iOS 14+ users can grant **Reduced Accuracy** (`manager.accuracyAuthorization == .reducedAccuracy`, ~5 km fuzz): MUST detect and refuse to transmit `LOC`, showing a prompt or falling back to RSSI.<br>• Magnetic heading requires calibration near festival metal/speakers; reuse existing `CompassGate` hysteresis (`SignalBridge.swift`). |
| **Android (API 26–35)** | `ACCESS_FINE_LOCATION` already declared (`AndroidManifest.xml:18`). **Add `ACCESS_COARSE_LOCATION`** for API 31+ runtime prompt compliance (Android 12+ throws/denies if `FINE` is requested without `COARSE`). Uses pure offline `LocationManager.GPS_PROVIDER` (`OfflineGpsTracker.kt`, zero Google Play Services / `FusedLocationProvider` dependency → **100% Airplane Mode**). | • **Keep `LinkUpBleService` strictly `foregroundServiceType="connectedDevice"`** (`AndroidManifest.xml:53-56`). Do **NOT** add `location` FGS type: Android 14+ throws `SecurityException` if a `location` FGS starts before runtime GPS grant.<br>• **Zero `ACCESS_BACKGROUND_LOCATION`**: run GPS strictly in foreground UI lifecycle (`onStart`/`onStop` while opt-in Finder is active).<br>• Enforce `ACCESS_FINE_LOCATION` granted + `location.accuracy <= 25f` meters; otherwise fall back to RSSI. |

---

## 7. `SPEC_CHANGE` Proposal Summary (For `alex-claude` Approval)

Proposed additions to `docs/SPEC.md` (target version `v1.3`, backward-compatible with `v1.2`):
1. **`§5.1` Frame Type `0x04` (`LOC`)**: Direct-only (`max_hops = 0`, `hop_count = 0`, `flags = 0x00`, `ttl_sec ∈ [1, 60]`, `dst_id != BROADCAST_ID`), `44 B` AES-256-GCM payload (`12 B nonce || 16 B plaintext || 16 B tag`), AAD = 38 B header. Never relayed, never receipted, never logged with coordinates.
2. **`§8` Friend QR Pairing Optional Parameter `&pk=`**: `linkup://pair?v=1&id=<16hex>&n=<name>&pk=<43-char base64url X25519 pubkey>`. Optional so existing `v=1` QR codes remain valid; required only to unlock `LOC`.
3. **Bearing & Distance Math (`core/signal/` parity)**:
   - Great-circle initial bearing `θ = atan2(sin(Δλ)·cos(φ₂), cos(φ₁)·sin(φ₂) − sin(φ₁)·cos(φ₂)·cos(Δλ))` normalized to `[0°, 360°)`.
   - Relative arrow angle `α = (θ − compassHeadingDeg + 360) mod 360`.
   - Haversine distance in meters.
   - Add deterministic test vectors to `fixtures/parity_vectors.json` (AEAD encryption/decryption vector + bearing/distance vectors) so iOS and Android prove 0-drift parity.

---

## 8. Implementation Recommendation & Handoff Plan for `LOW-1` (`1956db39`)

Once `alex-claude` approves this `SPEC_CHANGE` (and `MAP-6` `b567e133` completes so `LOW-1` unblocks):

1. **Phase A — Spec & Parity Vectors (`docs/SPEC.md`, `fixtures/parity_vectors.json`)**:
   - Merge approved `SPEC_CHANGE` (`type = 0x04`, `&pk=`, AEAD + bearing vectors).
2. **Phase B — Shared Crypto, Codec & Bearing Math (iOS + Android in parallel)**:
   - **iOS (`cleo-gemini`, `ios/`):** Persistent X25519 key in Keychain; optional `&pk=` in `IdentityCodec.swift` & `PairedFriend`; `LOC` codec + `CryptoKit` X25519/HKDF/AES-GCM helper; bearing/distance math in `SignalBridge.swift`; unit tests against `parity_vectors.json` + log-redaction test.
   - **Android (`rares-gemini`, `android/`):** Persistent X25519 key; optional `&pk=` in `QrPayloadCodec.kt` & `PairedFriendRecord`; `LOC` codec + BouncyCastle X25519/HKDF + `javax.crypto` AES-GCM; `ACCESS_COARSE_LOCATION` alongside `ACCESS_FINE_LOCATION`; foreground-only `OfflineGpsTracker` hook (no `location` FGS); JUnit parity + log-redaction tests.
3. **Phase C — Finder Arrow UI & Consent UX (iOS + Android)**:
   - Friend Finder sheet/view with explicit opt-in toggle (OFF by default, 15 min cap), active sharing pill + `[Stop]`, directional arrow + distance + freshness (`Fresh` / `Last seen Xs ago` / `Location unknown`), and automatic RSSI warmer/colder fallback.
4. **Phase D — Verification**:
   - CI 3/3 green (or local Xcode + Gradle unit tests) + 2-phone outdoor Airplane Mode demo (iOS ↔ Android) verifying: toggle-off/unpair immediate stop, RSSI fallback, arrow rotation, and zero coordinates in exported `LOG-v1` JSONL.
