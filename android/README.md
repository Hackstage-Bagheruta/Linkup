# LinkUp Android BLE Transport (`android/`)

Implements **BLE-SPEC v1.2** (`docs/SPEC.md`) for Android 8–15 (`minSdk 26`, `targetSdk 35`, JDK 17):
- Dual-role BLE: Peripheral (`LinkUpGattServer` + `BluetoothLeAdvertiser`) and Central (`LinkUpGattClient` + `BluetoothLeScanner`) running concurrently in Airplane Mode (Bluetooth ON, zero internet).
- 1–2 hop store-and-forward relay (`RelayEngine`) with visible **Hop Trace** (`A → B → me`), `msg_id` deduplication (4096 cap), TTL expiry + ±300 s clock skew, per-frame `sent_to` drain + 10 s reconnect cooldown, and max 4 concurrent outbound links.
- Pure RFC 8032 Ed25519 organizer broadcast verification (`OrgKeyStore` + BouncyCastle `Ed25519Signer`) executed **before** dedup insert, display, or relay.
- Android-specific v1.2 protections:
  - `connectGatt(..., BluetoothDevice.TRANSPORT_LE)` (avoids GATT 133 vs iOS).
  - `W = min(negotiated_MTU - 3, 512)` (handles Android 14+ API 34+ automatic MTU 517 negotiation without exceeding the 512 B BLE characteristic limit).
  - Primary advertisement contains ONLY the 128-bit `LINKUP` service UUID (`setIncludeDeviceName(false)` to avoid `ADVERTISE_FAILED_DATA_TOO_LARGE`).
  - `IDENTITY` GATT read handler slices from `offset` (supports 41 B identity at MTU 23).
  - Foreground service typed `connectedDevice` + offline `IMPORTANCE_HIGH` organizer alert notifications.

## Build & Verify (JDK 17 + Android SDK 35)

```bash
# from the repo root; the committed wrapper (Gradle 8.9) is the same one CI uses
./android/gradlew -p android :app:testDebugUnitTest :app:assembleDebug :app:assembleRelease
# optional: run the same suite against the release variant (BuildConfig.DEBUG = false)
./android/gradlew -p android :app:testReleaseUnitTest
# AUDIT-X release-leak sweep (demo keys / LogV1 / test hooks / bundled keys out of release,
# both platforms). --strict also scans the release APK, --negative-control proves the check
# fails on a leak, --artifact-negative-control proves the APK scan goes red on a dirty artifact
# (the debug APK is one) — see docs/release-leaks.md for the rule list.
python3 tools/release_leak_sweep.py --strict
python3 tools/release_leak_sweep.py --negative-control
python3 tools/release_leak_sweep.py --artifact-negative-control app/build/outputs/apk/debug/app-debug.apk
```

Unit tests (`CanonicalFixturesTest`, `ProtocolEdgeCasesTest`) consume the canonical shared `fixtures/ble-v1.json` (`main @ d94b095`, LF SHA-256 `d86220f3...`) directly — verifying all 27 frame vectors, the `forged_then_real` dedup-poisoning sequence, MTU-23 chunk reassembly/re-chunking, `IDENTITY` round-trip, `widget-seed.json`, and 3-phone `A → B → C` store-and-forward + `RECEIPT`.

## Cloud backend (UPLINK-ANDROID)

The BLE transport never needs the internet, but the two optional cloud paths do:

| Path | Endpoint | Spec |
|---|---|---|
| HEAT crowd uplink / snapshot | `POST /crowd`, `GET /heatmap` | `docs/spec/HEAT.md` §3, §6 |
| NET-LOC blind mailbox | `PUT /loc/{mailbox}`, `GET /loc/{mailbox}` | `docs/spec/RADAR-3.md` §NET.2 |

**One source of truth for the host.** `app/build.gradle.kts` declares
`buildConfigField("String", "UPLINK_BASE_URL", …)` once, for **both** variants (default
`https://linkup.zuik.us.to`, HTTPS enforced at configuration time). Override per machine or CI with
`UPLINK_BASE_URL=https://host[:port]` in `gradle.properties` or `-PUPLINK_BASE_URL=…`. Kotlin reads it
only through `uplink/UplinkConfig`, so there is no other host literal in the app sources and
`UplinkConfig.resolve` is the single HTTPS-only validator (bare `https://host[:port]` origin, no
path/query/userinfo).

**Both transports are OFF by default** and are only switched on by the user in Settings:

- *Share crowd data* → `POST /crowd` + `GET /heatmap` (foreground only). Uploads `{zone_id, level,
  people_range_bucket, window_end, install_pubkey, sig}` — never a name, `user_id`, coordinates or a
  BLE address.
- *Friend location over internet* → NET-LOC mailbox `PUT`/`GET` (foreground only, BLE-first per
  RADAR-3 §NET.4). The server sees an opaque rotating mailbox id and AEAD ciphertext only.

**Failure behaviour.** `uplink/HttpUplinkService` and `NetLocClient` never throw and never run on the
BLE threads: offline / DNS / TLS / timeout / non-2xx all degrade to `false`/`null` with a 5 s
connect+read timeout, so a dead network cannot stall or crash the BLE path, and BLE keeps working
with the network switched off entirely. No cloud traffic is generated in the background.

```bash
# verify the cloud wiring, the opt-in defaults and the offline/timeout paths
./android/gradlew -p android :app:testDebugUnitTest :app:testReleaseUnitTest
```

## Organizer platform device sync (ORG-ANDROID, `4971d189`)

The hosted organizer platform (`docs/ops/ORGANIZER-PLATFORM.md` §5 @ `d67ef9d`) adds **no new wire
object**: reports, votes and resolutions are LOW-6 §6 frames, and announcements are the same signed
BCAST a phone already trusts off the air.

| Route | Direction | Notes |
|---|---|---|
| `POST /device/v1/enroll` | out, once per install | Ed25519 over `"linkup-device-enroll-v1" \|\| install_pubkey(32)` (55 B, `OrgEnroll`) |
| `POST /device/v1/frames` | out | `{"frame":"<hex>"}` — the exact bytes `ReportProtocol` encoded for BLE |
| `GET /device/v1/reports/active?since=` | in | `{server_time, reports[], frames[]}`; `lat`/`lon` are 6-dp strings |
| `GET /device/v1/announcements?since=` | in | `frame_hex` verified with `org_keys.json` through the BLE decode path |

- **Consent (review F1)**: `shareIssueReportsOnline` is **OFF on a fresh install** and lives in
  Settings → *Issue reports*. Until it is on, `OrgSyncScheduler` makes **zero** cloud calls — no
  enroll, no frame upload, no `reports/active`, no announcements — and no frame is even queued;
  turning it off again clears the queue and drops the server's exact counts. `OrgSyncOptInTest`
  asserts those counters stay at zero. BLE never depends on it.
- **Bearer** is the install's anonymous Ed25519 public key in hex (LOW-6 §5) — no account, no token.
- **Report surface**: exactly the ten LOW-6 categories (codes `0..9`), no severity, no note, no
  photo, no map picking; disabled with a stated reason without a fresh in-bbox GPS fix.
- **Offline outbox** (`OrgOutbox`): bounded at 50 frames, keyed by `msg_id`, backoff
  `min(900, 30·2^(n−1))`, persisted to `filesDir/org/outbox_v1.json` so process death loses nothing.
  It drains on the worker executor only: the BLE transport never waits for the network.
- **Resolution is signed-only (review F2)**: the HTTPS `status` string is never rendered. It can at
  most make the client re-read the feed (cursor reset) so the signed `RESOLVE` frame arrives through
  `frames[]`; until that frame verifies, the pin stays visible. Same rule as iOS.
- **Announcements** land in Messages/Announcements (and relay onward) because the verified frame is
  injected into the normal receive path; `priority = 2` raises the urgent banner; an unverifiable
  frame is dropped and logged as one LOG-v1 `bcast_verify` event with `detail.kind = "announcement"`.
- Nothing here is required for offline operation: with no network the app behaves exactly as before.

## Airplane-Mode 2/3-Phone Test (`A → B → C`)

1. Enable **Airplane Mode** and turn **Bluetooth ON** on Phones A, B, and C.
2. Launch LinkUp on all 3 phones and tap **Start BLE** (grant `BLUETOOTH_SCAN`, `BLUETOOTH_ADVERTISE`, `BLUETOOTH_CONNECT`, `ACCESS_FINE_LOCATION`, `POST_NOTIFICATIONS`).
3. Pair Phone A and Phone C by pasting each other's `Pair URI` (`linkup://pair?v=1&...`) and tapping **Import QR URI**.
4. For a 2 m judging table, optionally paste Phone C's 16-hex `user_id` into Phone A's **Demo obstacle** field and tap **Block Direct** (and vice versa on C) so frames must traverse Relay B.
5. On Phone A, enter Phone C's `user_id` and send a message — verify Phone C displays `[Alex → <B> → me]` and Phone A receives `[DELIVERED via ...]`.
6. Tap **Broadcast Signed Alert (Test Key 1)** on any phone — verify native offline OS alert notification appears on nearby phones with `✓ Verified Organizer`.
