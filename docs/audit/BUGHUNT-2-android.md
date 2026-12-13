# BUGHUNT-2 — Android service lifecycle, threading and permission edge cases

Review of `android/app/src/main/java/org/linkup/app/{ble,uplink,map,protocol}/**` on `origin/main`
(`8e0811f`, i.e. task baseline `df0ad4b` or later). Branch: `bugfix/android-lifecycle-hunt`.
Task: `c76efadb`. Line numbers below refer to **`origin/main`**, not to the patched tree.

Judged against the app's two hard rules:

1. a malformed frame from a stranger must never crash the phone;
2. nothing time-critical may block the BLE queue.

## What was actually run (and what was not)

| Check | Result |
| --- | --- |
| `kotlinc` type-check of `ble/`, `protocol/`, `uplink/`, `signal/` against `android-35/android.jar` + cached JUnit/org.json/bcprov | **clean — 0 errors in those packages** (the only errors in the whole `main/java` tree are in `MainActivity.kt`, `map/FestivalMapView.kt`, `ui/QrScanActivity.kt`, `map/MapStyleExpressions.kt`, `ui/QrCodeRenderer.kt`, `widget/LinkUpAppWidgetProvider.kt`, which need AndroidX/Mapbox and were not touched by this branch) |
| New pure-logic tests, run under JUnit 4.13.2 on JDK 11 | **22 tests, all pass** (`BleOpGuardTest`, `ScanRestartPolicyTest`, `UiNotifyCoalescerTest`, `BoundedAppendListTest`, `PeerRequestTimestampsTest`) |
| `SeenSetPersistCoalescingTest` + pre-existing `DedupPersistenceTest` | **7 tests, all pass** — the new coalescing does **not** break the durability contract the old tests pin |
| `./gradlew :app:compileDebugUnitTestKotlin` | **NOT run — deliberately queued, not attempted.** This host has JDK 17 at `$HOME/.local/share/jvm/jdk-17` (Temurin 17.0.20.1) plus `ANDROID_HOME=$HOME/Android/Sdk`, so the command is runnable; it was left to the single Gradle slot owner (android2) instead of being started from here. The queued run narrows to the three risky call sites: `BoundedAppendList` (3 sites in `LinkUpBleService`), the `notifyUi()` posting, and the `BleOpGuard` closures. |

No device was touched (the phone lock belongs to the QA worker), so **no patch here is verified
against real BLE hardware**. Items that need hardware judgement are listed in
[Field checklist](#field-checklist--reviewed-but-not-shipped-blind) instead of being "fixed".

## Findings, sorted by severity

Severity order: **crash** > **silent wrongness / silent stop** > **leak** > **battery / jank**.
"Status" says what this branch does about it.

| ID | Severity | Location (origin/main) | Trigger | User-visible consequence | Status |
| --- | --- | --- | --- | --- | --- |
| BH2-01 | crash | `ble/LinkUpBleService.kt:304` (write `:1014`, prune `:1588`, read `:1603`) | A paired friend's `LOC` arrives on the GATT worker thread *while* the 1 s main-thread tick runs `lastReqAtByPeer.entries.removeAll { }` on the same plain `HashMap` | `ConcurrentModificationException` **on the main thread** in a `Handler` callback → process death, mid-festival, with no UI to explain it. Normal operation, not abuse. | **fixed** (`PeerRequestTimestamps`, `ConcurrentHashMap`) |
| BH2-02 | crash | `ble/LinkUpGattClient.kt:922` `connectGatt`, `:1047`/`:1052` `writeCharacteristic`, `:956` `readCharacteristic`, `:946` `discoverServices`, `:935` `requestMtu`, `:392` `startScan` | `BLUETOOTH_SCAN`/`BLUETOOTH_CONNECT` revoked while the FGS is already running (user revokes "Nearby devices", OS auto-revokes an unused app, MDM policy, restore to a new phone), or the adapter is switched off between the `hasConnect()` check and the call | `SecurityException`/`IllegalStateException` escapes into the `LinkUpBleClient` handler thread or `onStartCommand` → app crash on exactly the event the code was trying to survive | **fixed** (`BleOpGuard`) |
| BH2-03 | crash | `ble/LinkUpGattServer.kt:150` `openGattServer`, `:193` `startAdvertising` (called from `onStartCommand` on the main thread) | Same permission revocation, adapter off, an already-registered advertiser, or `ADVERTISE_FAILED_DATA_TOO_LARGE` | Startup crash; also leaked the half-opened `BluetoothGattServer` on every failed start (`:178`, `:209` `close()` was skipped when `BLUETOOTH_CONNECT` was already gone) | **fixed** (`BleOpGuard` + close-on-failure) |
| BH2-04 | silent stop + battery | `ble/LinkUpGattClient.kt:311` `onScanFailed`, `:513` `restartScanForUrgentDelivery` (reached from `:445` `requestUrgentPairingDelivery`, i.e. once per accepted `FRIEND_REQ`) | (a) any scan failure — incl. our own doing — only cleared `isScanning` and logged; nothing ever restarted the scan. (b) a stranger sending `FRIEND_REQ` frames a few times per second forces a stop+start of **both** scanners per frame | (a) relay silently dead for the rest of the service lifetime while the UI still says "connected"; (b) radio churn, battery burn, and the platform's scan-frequency quota (`SCAN_FAILED_SCANNING_TOO_FREQUENTLY`) then trips (a) | **fixed** (`ScanRestartPolicy`: coalesced restarts + bounded-backoff recovery) |
| BH2-05 | battery / jank (ANR-adjacent) | `ble/LinkUpBleService.kt:2681` `notifyUi`, `:2671` `appendLog` | `notifyUi()` is called inline on *whatever* thread changed state — the GATT worker on every received frame, the BLE handler on every advert, `appendLog()` on **every log line**. `MainActivity.onStateChanged()` does `runOnUiThread { renderState() }` | Remote frame rate drives an unbounded stream of full UI re-renders on the main thread; the relay competes with its own UI for the thread that also has to service the FGS notification and the location ticks | **fixed** (`UiNotifyCoalescer`: ≤ 1 queued render) |
| BH2-06 | leak | `ble/LinkUpBleService.kt:378` `deliveredBroadcasts` (+ `:446` `readBroadcastIds`) | Every verified `ALERT` — ours or relayed from a stranger inside a signed BCAST — appends an entry holding the full body text; nothing is ever removed | Unbounded heap growth in a service that must run for hours with the screen off, on a phone already holding BLE buffers | **fixed** (`BoundedAppendList`, cap 128, read-ids follow eviction) |
| BH2-07 | battery + contract violation ("nothing may block the BLE queue") | `protocol/RelayEngine.kt:750` `insertSeenLocked` → `:778` `persistSeenLocked`, both inside the `@Synchronized` `onReceiveRaw` (`:323`) | Every accepted `msg_id` rewrites the **whole** persisted dedup set (`FileSeenSetStore.save`: up to 4096 lines, temp file + rename) **while holding the engine monitor**, which the BLE client also needs on its handler thread (`eligibleFramesFor`) and the main thread needs for `enqueueDirectFrame` | Hundreds of KB/s of flash I/O in the one lock the delivery path shares; visible as delivery stalls and battery drain under crowd traffic | **fixed** (opt-in coalescing, flush on stop/destroy; default `0` keeps the old durability behaviour) |
| BH2-08 | silent wrongness | `ble/LinkUpBleService.kt:1435,1501,1599` + `ble/PeerSessionRegistry.kt` (`clockMs = System.currentTimeMillis`) | Wall-clock jump (NTP sync when the phone touches wifi, user changes the time, timezone/DST tooling) | Peer/LOC/NET freshness gates compare wall-clock stamps: a forward jump makes every friend look "gone" (sharing stops, radar empties), a backward jump makes `(now - lastSeen)` negative so the pairing-ACK / NET gates stop firing. Silent, self-healing only after the affected windows pass | **not shipped** → field checklist |
| BH2-09 | jank / ANR risk | `ble/LinkUpBleService.kt:452` `onCreate` (identity keygen, `FileSeenSetStore.load`, `ConversationHistoryStore` load, `OrganizerKeyImportCoordinator.restoreImported`, `:2264` `loadStageGeofence` parsing `nibiru.geojson`, widget seed) | Cold start / `START_STICKY` restart; all of it runs on the main thread **before** the FGS notification is posted | Cold-start jank and a real ANR risk on a slow phone, in the 5 s window Android gives `startForeground()` | **not shipped** → field checklist (moving init to the worker changes first-frame ordering; must be measured) |
| BH2-10 | battery | `ble/LogV1.kt:116` `appendLine`, `ble/ConversationHistoryStore.kt:29→231/251` | Per log line: open `FileOutputStream`, write, flush, close. Per delivered message/status change: rewrite the whole history file. Both are driven by *remote* traffic | Flash write amplification and battery drain that scales with crowd density; contributes to BH2-07's stall | **not shipped** → field checklist (buffered writer / deferred history flush is safe in principle but changes on-crash diagnostics) |
| BH2-11 | contract violation (latent) | `protocol/RelayEngine.kt:413` (+ every other `listener?.` inside the monitor) | `onMessageDelivered` → `conversationStore.addMessage` → `persistToDisk()` runs **while the engine monitor is held** | The BLE client thread blocks behind a file write when a message is delivered to us | **not shipped** → field checklist (needs the listener callbacks moved outside the monitor: a real refactor of `onReceiveRaw`, not a one-liner) |
| BH2-12 | leak | `ble/LinkUpBleService.kt:722` `workerExecutor.shutdownNow()` | `NetLocClient.putMailbox`/`getMailboxWithStatus` block on sockets with 5 s timeouts and are not interruptible mid-read | The executor's thread outlives `onDestroy()` for up to the timeout, holding a `Context` reference; state updates from that thread are dropped by `executeSafe` but the work still happens | accepted (bounded ≤ 5 s); noted, no patch |
| BH2-13 | leak (small) | `ble/NetLocClient.kt:67,88` `URL(...)` outside the `try` | `MalformedURLException` on a hand-edited `UPLINK_BASE_URL` | Kills the worker task without the `{ -1 }`/`{ responded=false }` contract; `finally` blocks still run, so impact is a lost sync cycle + a replaced pool thread | accepted (needs a misconfigured build); noted, no patch |
| BH2-14 | silent wrongness (minor) | `ble/LinkUpGattServer.kt:60-75, 82-88` | `sendResponse` is skipped entirely when `hasConnect()` is false (write) or the uuid mismatches after a revoke | A peer's ATT request goes unanswered until it times out — the *other* phone sees a 15 s stall, not us | accepted; noted, no patch |
| BH2-15 | silent wrongness (minor) | `ble/SharedLocationController.kt:198` + `LinkUpBleService.stopBleTransport` | `stopAll()` clears the flags but keeps `lastLocation`, and the service keeps its own copy | The map's own dot / stage geofence keep using a fix from before the user stopped sharing, until the age gate expires | accepted; noted, no patch |

### Detail on the four crash/silent-stop fixes

**BH2-01** — `lastReqAtByPeer: HashMap` → `PeerRequestTimestamps` (backed by `ConcurrentHashMap`,
`pruneOlderThan` is weakly consistent). Same call sites, no behaviour change. Test
`PeerRequestTimestampsTest.concurrentWritesAndPruneNeverThrow` reproduces the interleaving
(4 writers + a pruning reader); with a `HashMap` it throws `ConcurrentModificationException`.

**BH2-02 / BH2-03** — `BleOpGuard.guard { }` converts the two documented platform failures into a
close reason (`permission_revoked`, `adapter_off`) that the BLE session logs and tears down with,
and deliberately lets anything unexpected (`NullPointerException`, …) stay loud. `LinkUpGattServer.start()`
also closes the GATT server it just opened when `addService`, the advertiser lookup, or
`startAdvertising` fails, and `stop()` now always attempts `close()` (previously skipped when
`BLUETOOTH_CONNECT` was already revoked → leaked server + callback for the process lifetime).

**BH2-04** — `ScanRestartPolicy` (pure): (a) voluntary restarts (urgent pairing delivery) are
coalesced to at most one per 2 s — a suppressed restart costs at most a 2 s delay on the ACK, while
the advert stream keeps repeating; (b) `onScanFailed` arms a recovery attempt with 5→10→20→40→60 s
backoff, cancelled by `stopScanning()` so a queued recovery can never resurrect a scan the user
stopped. Timestamps for (a) use `SystemClock.elapsedRealtime()`, so a wall-clock jump cannot fake an
interval.

**BH2-05 / BH2-06 / BH2-07** — coalesced UI render; bounded announcement history with read-ids
following eviction; and dedup persistence that writes at most once per 2 s window, flushed by
`stopBleTransport()` and `onDestroy()`. Worst case after a hard kill is re-delivering messages seen in
the last ≤ 2 s — the same class of loss as today's RAM-only state, and the pre-existing durability
tests still pass unchanged (they run with the default interval `0`).

## Checked and clean (do not re-audit)

| Area | Verdict |
| --- | --- |
| Coroutine scope leaks after service stop | **N/A** — there are **zero** coroutines, `GlobalScope`s or `Dispatchers` in `ble/`, `map/`, `protocol/`, `uplink/` (single `ExecutorService` + `HandlerThread`, both torn down in `onDestroy`, plus `executeSafe` for rejection) |
| `BroadcastReceiver` registration | **N/A in scope** — the only receiver lives in `MainActivity` (`registerBluetoothStateReceiver`/`unregister…`, API-33 `RECEIVER_NOT_EXPORTED` flag) and is paired in `onStart/onStop`. Nothing registers a receiver in `ble/`, `map/`, `protocol/`, `uplink/` |
| `ChunkReassembler` (malformed chunk from a stranger) | clean: `@Synchronized`, per-`(address, frame_seq)` keyed, prunes on 10 s timeout and on disconnect, rejects `chunk<5`, `chunk_count==0`, `idx>=count`, count mismatch, conflicting duplicate, > 512 B. The `!!` at `ChunkCodec.kt:128` is provably unreachable (`receivedCount == chunkCount`) |
| `FrameCodec`/`RelayEngine.onReceiveRaw` on hostile frames | clean by contract: header/length validated first, expiry + clock-skew gates, BCAST signature verified **before** deliver/relay/dedup-insert, direct-only frames never relayed; no `!!` on parsed wire fields anywhere in `FrameCodec` |
| `PeerSessionRegistry` peer maps (`ConcurrentModification` on peer maps) | clean: every accessor is `@Synchronized`, including `snapshots()`; iterators are never shared across the lock |
| `SharedLocationController` receiver/listener hygiene | clean: one `LocationManager` listener for both Radar and Map, `CopyOnWriteArrayList` of callbacks, `removeUpdates` on `stopAll`, permission checked before `requestLocationUpdates`, `try/catch` around provider registration |
| Foreground-service type / Doze | clean: `resolveForegroundServiceTypes` + `startForegroundCompat` fall back to `connectedDevice` when Android 14 refuses the location type, `START_STICKY`, `POST_NOTIFICATIONS` checked before `notify`, `VIBRATE` checked and exception-guarded |
| `NetLocClient` threading | clean: only ever called from the worker executor; `ConcurrentHashMap` state; bounded `recentMidsByPeer` (4/peer); connect+read timeouts set on every request; HTTPS enforced by `UplinkConfig` |
| `HeatmapSync`/`HttpUplinkService` | clean for this audit: opt-in, foreground-only, `AtomicBoolean`-guarded, runs on the worker executor, never on a BLE thread |
| `PairingAckPolicy` / `OutboundRetryPolicy` / `IdentityConnectGate` clocks | clean: these already use `elapsedRealtime` consistently; no mixed-clock comparison found |
| Advertiser restart storm | clean: `LinkUpGattServer.start()` is only called from `startBleTransport()`; `onStartFailure` does not self-restart in a loop (it is now also closable — see BH2-03). The *scan* side was the storm (BH2-04) |
| `map/` main-thread work | out of scope here: the map views need AndroidX/Mapbox to type-check, so they were reviewed only by reading; no BLE/threading interaction found beyond `setMapOpen` |

## Field checklist — reviewed but not shipped blind

These need a phone (or a measured trace) before they are worth changing; each has a concrete plan.
**BH2-08 … BH2-11 now have a runnable per-item procedure in `docs/ops/PHONE-QA-BUGHUNT-2.md`**
(what to do, what to watch, what a FAIL implies) — run that, do not re-derive it from this section.

1. **BH2-08 wall clock vs `elapsedRealtime`.** Unify in-process freshness (`PeerSnapshot.lastSeenMs`,
   RADAR-3 LOC/NET TTLs, RSSI sample `atSec`) on `elapsedRealtime`, keeping wall clock only for wire
   timestamps (`createdAt`, `expiresAt`, LOC `rxAt`). Repro on device: set the clock forward 30 min
   with friends paired, watch the radar empty and sharing stop. Mechanical but wide (≈ 12 files,
   `PeerSessionRegistry` constructor, `RssiEst`, `Radar3`, `Radar6FixHistory`), and every one of those
   TTLs has a unit test — doing it blind risks silently wrong ageing.
2. **BH2-09 main-thread `onCreate`.** Move `loadStageGeofence`, `FileSeenSetStore.load`,
   `ConversationHistoryStore` load, key generation and `restoreImported` behind the worker executor,
   then gate the first `onReceiveRaw` on init completion. Measure cold start + `startForeground` on the
   QA phone before/after.
3. **BH2-10 log/history write amplification.** Batch `LogV1` lines through one buffered stream with a
   flush on idle/stop, and debounce `ConversationHistoryStore.persistToDisk`. Must be validated with
   the log-export and crash-diagnostics flow, otherwise we lose the LOG-v1 evidence we rely on for
   field debugging.
4. **BH2-11 listener callbacks inside the engine monitor.** Collect the listener events into a list
   during `onReceiveRaw` and dispatch them after the monitor is released. Needs a careful read of
   `markSentTo`/receipt ordering plus the existing relay tests; it is the correct end state for the
   "never block the BLE queue" rule, but not a patch to land untested.
5. **BH2-04 tuning.** `MIN_RESTART_INTERVAL_MS = 2 s` and the 5–60 s recovery backoff are judgement
   calls: check pairing-ack latency (`pairing_ack_tx_path` `ms_since_req`) in a 2-phone test and
   confirm scan recovery actually fires when Bluetooth is toggled off/on.

## Patch summary

New files (all pure Kotlin, JVM-tested):

- `ble/BleOpGuard.kt` — converts the documented BLE platform exceptions into close reasons.
- `ble/ScanRestartPolicy.kt` — restart coalescing + failure backoff (pure policy).
- `ble/UiNotifyCoalescer.kt` — one queued UI render at a time.
- `ble/BoundedAppendList.kt` — FIFO-bounded list with an eviction hook.
- `ble/PeerRequestTimestamps.kt` — concurrent per-friend LOC request timestamps.

Modified: `ble/LinkUpBleService.kt` (BH2-01/05/06/07 wiring), `ble/LinkUpGattClient.kt` (BH2-02/04),
`ble/LinkUpGattServer.kt` (BH2-03), `protocol/RelayEngine.kt` (BH2-07). The changes arrive as three
functional commits (helpers+tests, BLE platform guards, service wiring) so each can be reverted on its
own.

Tests added: `BleOpGuardTest`, `ScanRestartPolicyTest`, `UiNotifyCoalescerTest`,
`BoundedAppendListTest`, `PeerRequestTimestampsTest`, `SeenSetPersistCoalescingTest`.
