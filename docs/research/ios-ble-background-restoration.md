# Research: iOS Core Bluetooth Background Reception, State Restoration & Notification Limits

- **Task:** `b582a4b0` (feeds `LOW-9` `b491a7dd`)
- **Author:** `ania-gemini`
- **Repository Baseline Audited:** `origin/main @ 29c54ee` (research-only; zero code, Info.plist, or protocol changes)
- **Scope:** Validate current LinkUp iOS BLE setup, evaluate Apple-supported Core Bluetooth background execution & state restoration, assess Live Activities / WidgetKit / newer background APIs, recommend a truthful offline fallback, and define a real-device test matrix.

---

## 1. Current Repository Audit (`origin/main @ 29c54ee`)

Verified directly in source files:

1. **Missing `UIBackgroundModes` (`ios/project.yml:27–45`):**
   - `Info.plist` declares `NSBluetoothAlwaysUsageDescription`, `NSCameraUsageDescription`, and `NSLocationWhenInUseUsageDescription`, with deployment target `iOS 16.0`.
   - **`UIBackgroundModes` is completely absent** — neither `bluetooth-central` nor `bluetooth-peripheral` is declared. As soon as LinkUp is backgrounded or the screen locks, iOS suspends Core Bluetooth execution within seconds.
2. **No Core Bluetooth State Preservation / Restoration (`ios/LinkUp/BLE/LinkUpBLEManager.swift:182–191`):**
   - Both `CBCentralManager` and `CBPeripheralManager` are initialized with `[...OptionShowPowerAlertKey: true]` only — **no** `CBCentralManagerOptionRestoreIdentifierKey` or `CBPeripheralManagerOptionRestoreIdentifierKey`.
   - Neither `centralManager(_:willRestoreState:)` nor `peripheralManager(_:willRestoreState:)` is implemented.
3. **Unused `isBackgroundScanMode` Path (`ios/LinkUp/BLE/LinkUpBLEManager.swift:113, 271–284, 452`):**
   - `LinkUpBLEManager` already defines `setBackgroundScanMode(_:)` (switching `scanForPeripherals` between `withServices: nil` in foreground for passive HLL vs. `withServices: [BLEConstants.serviceUUID]` in background).
   - **Verified gap:** Across the entire `ios/` tree (`LinkUpApp.swift`, `AppState.swift`, `RadarView.swift`, `MessagesView.swift`), **`setBackgroundScanMode` and `setPassiveCrowdScanEnabled` have zero call sites**, and `@Environment(\.scenePhase)` is never observed. Consequently, LinkUp always scans with `withServices: nil` + `CBCentralManagerScanOptionAllowDuplicatesKey: true` — a configuration iOS explicitly ignores in the background.
4. **Current Receive Path (`LinkUpBLEManager.swift:371–410`, `AppState.swift:320–423`):**
   - Inbound frames arrive solely via **GATT Peripheral writes** (`peripheralManager(_:didReceiveWrite:)` → `ChunkReassembler.ingest` → `onFrameReceived` → `AppState.handleIncomingRawFrame` → `RelayEngine.receive`).
   - Outbound transport is **push-only** (`BLE-SPEC v1.2 §3.3`): sender Central connects to receiver Peripheral and writes `INBOX`. There is no pull/notification-based inbox fetch from a Central role.
   - `UNUserNotificationCenter` is not imported or requested anywhere in `ios/`.

---

## 2. Apple-Documented Core Bluetooth Background Behavior

### 2.1 Background Modes (`UIBackgroundModes`)
Per Apple's *Core Bluetooth Background Processing for iOS Apps* [1]:
- **`bluetooth-central`**: Permits scanning (strictly with explicit `[CBUUID]` service filters; `withServices: nil` is ignored and `CBCentralManagerScanOptionAllowDuplicatesKey` is coalesced/ignored in background), maintaining connections, and waking the app briefly (typically ~10 s per event) when a matching peripheral advertises, connects, or sends characteristic updates.
- **`bluetooth-peripheral`**: Permits continuing to advertise and waking the app briefly to handle incoming `didReceiveRead` / `didReceiveWrite` GATT requests from connected Centrals.

### 2.2 Critical Cross-OS Limit: The Apple Advertising Overflow Area
Per Apple's documented peripheral background advertising rules [1][2]:
- When an iOS `CBPeripheralManager` enters the background (or screen locks):
  1. `CBAdvertisementDataLocalNameKey` is stripped.
  2. All UUIDs in `CBAdvertisementDataServiceUUIDsKey` (including LinkUp's 128-bit `LINKUP` UUID `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00`) are moved out of the standard BLE advertisement payload into Apple's proprietary **Overflow Area** (Manufacturer Specific Data, Apple company ID `0x004C`).
  3. Advertising interval is significantly slowed by iOS to save battery.
- **Concrete impact on LinkUp's push-only protocol:**
  - **iOS → backgrounded iOS:** **Works (best-effort, higher latency).** Another iOS `CBCentralManager` scanning explicitly for `[BLEConstants.serviceUUID]` reads the Apple Overflow Area natively, discovers the backgrounded iPhone, connects, writes `INBOX`, and wakes the receiver's `peripheralManager(_:didReceiveWrite:)` so it can post a local `UNUserNotification`.
  - **Android → backgrounded iOS:** **DOES NOT DISCOVER reliably.** Android's `BluetoothLeScanner` cannot decode Apple's proprietary Overflow Area bitmask for a 128-bit custom service UUID. Therefore, **an Android sender cannot discover a newly encountered backgrounded/locked iPhone** to push a frame to its `INBOX` under the current push-only protocol (`BLE-SPEC v1.2 §3.1` already notes this as a known iOS constraint).
  - **Already-known iOS peripheral + Android Central:** Even if Android caches the iPhone's RPA MAC address, iOS rotates RPAs periodically (~15 min), breaking direct address reconnects once rotated.

### 2.3 State Preservation & Restoration (`willRestoreState`)
Per Apple's *Core Bluetooth State Preservation and Restoration* docs [1][3][4]:
- Passing stable string IDs via `CBCentralManagerOptionRestoreIdentifierKey` and `CBPeripheralManagerOptionRestoreIdentifierKey` and implementing `centralManager(_:willRestoreState:)` / `peripheralManager(_:willRestoreState:)` lets iOS monitor pending scans, connections, and published GATT services after **system memory termination**, relaunching the app in the background (~10 s execution budget) when an event arrives.
- **Hard SwiftUI / App-lifecycle requirement:** Managers must be instantiated with the **exact same** restore identifiers immediately at launch (`AppDelegate` / `LinkUpApp.init`), **before** any UI/onboarding gate (`LinkUpApp.swift` currently delays `appState.start()` until `.onAppear` after `UsernameOnboardingView` — state restoration will fail if managers are not created immediately on cold background relaunch!).
- **Hard Apple limit on Force-Quit:** If the user explicitly swipes LinkUp up in the App Switcher (**force-quit**), iOS **permanently cancels all Core Bluetooth state preservation/restoration** and stops advertising/scanning until the user manually opens LinkUp again [1]. No iOS API bypasses user force-quit.

---

## 3. Lifecycle State Matrix: Guarantees vs. Limits

| App State | iOS → iOS Receive (`bluetooth-peripheral` + `central` + Restoration) | Android → iOS Receive (Current Push-Only `SPEC v1.2`) | Can Post Local `UNUserNotification`? | Delivery Guarantee |
|---|---|---|---|---|
| **1. Foreground (screen awake)** | Yes (fast, `< 2 s`) | Yes (fast, `< 2–5 s`, proven in Gate 2) | Optional (in-app banner) | Best-effort BLE (high) |
| **2. Backgrounded / Screen Locked (suspended)** | **Yes (best-effort, throttled)** via Apple Overflow Area + explicit `[serviceUUID]` scan on iOS peers; iOS wakes app briefly (~10 s) on `didReceiveWrite` | **No for new/rotated-RPA Android peers** (Android cannot parse Apple Overflow Area); only possible if a **foreground iOS relay** bridges `Android → iOS relay → locked iPhone` | **Yes** — inside the `didReceiveWrite` wake window when a frame delivers | Best-effort, **not guaranteed**; higher latency (`5–30+ s`) |
| **3. System-Terminated (jetsam / memory pressure) + Restoration** | **Yes (best-effort)** if `RestoreIdentifierKey` + `willRestoreState` + eager manager init at launch are implemented; iOS relaunches app in background on `INBOX` write | **Same Android Overflow Area limitation as #2** | **Yes** — on background relaunch after `RelayEngine.receive` delivers | Best-effort, subject to iOS power/thermal throttling |
| **4. User Force-Quit (swiped up)** | **NO** — Apple permanently disables BLE restoration, advertising, and scanning | **NO** | **NO** | **0% until user manually reopens app** |

*Separation of documented facts vs. assumptions:*
- **Documented Apple facts [1–5]:** `UIBackgroundModes` requirements, `withServices: nil` ignored in background, Overflow Area behavior for backgrounded peripherals, ~10 s background wake budget, force-quit cancelling state restoration, Live Activity foreground-start / no-BLE-keepalive rule, WidgetKit daily reload budget.
- **Engineering inference (needs device measurement in §6):** Exact background wake latency on iOS 18–26 (`iPhone 13 Pro` / `15 Pro` / `15 Pro Max`) under Airplane Mode and 2-hop `Android → iOS relay → locked iPhone` bridge latency.

---

## 4. Evaluation of Live Activities, WidgetKit & Newer iOS Background APIs

1. **Live Activities (`ActivityKit`, iOS 16.1+) [5]:**
   - **Does it keep BLE reception alive?** **No.** ActivityKit does **not** grant background CPU time, radio access, or Core Bluetooth persistence.
   - **Constraints:** Must be started in the foreground (`Activity.request`), requires `NSSupportsLiveActivities = YES`, lasts at most **8 hours active** (Dynamic Island / active Lock Screen) + up to 4 hours stale (12 h total), and its high-frequency background update path relies on **APNs remote push tokens** — which are **100% unavailable in Airplane Mode / offline festivals**.
   - **Verdict:** Useful only as an optional Lock Screen status indicator updated locally *during* an already-triggered Core Bluetooth wake event — **never** as a BLE keepalive mechanism.
2. **WidgetKit (`LinkUpWidget`, iOS 14+) [6]:**
   - **Does it keep the app running?** **No.** Widgets run in a separate sandboxed extension rendering pre-computed `TimelineProvider` snapshots under a strict system daily budget (~40–70 reloads / 24 h). Calling `WidgetCenter.shared.reloadAllTimelines()` never keeps `LinkUpApp` or Core Bluetooth alive.
3. **`BGAppRefreshTask` / `BGProcessingTask` (`BackgroundTasks` framework) [7]:**
   - Scheduled opportunistically by iOS (typically minutes to hours apart, suppressed under Low Power Mode / battery constraints) and **cannot** listen continuously for incoming BLE writes. Not suitable for real-time messaging.
4. **Core Location `location` / Audio / VoIP background modes:**
   - Using unrelated background modes (`audio`, `location`) solely to keep BLE alive violates Apple App Store Review Guidelines (§2.5.4) and drains battery rapidly; rejected.

---

## 5. Recommendation & Truthful Product Fallback

1. **Implement honest best-effort iOS background reception + local notifications (for `LOW-9` `b491a7dd`):**
   - Add `UIBackgroundModes: [bluetooth-central, bluetooth-peripheral]` in `ios/project.yml`.
   - Add stable `CBCentralManagerOptionRestoreIdentifierKey` & `CBPeripheralManagerOptionRestoreIdentifierKey` + `willRestoreState` delegates in `LinkUpBLEManager.swift`, initializing managers eagerly at launch (not gated behind UI `.onAppear`).
   - Observe `@Environment(\.scenePhase)` in `LinkUpApp.swift` to call `bleManager.setBackgroundScanMode(phase != .active)` so background scans switch from `nil` (passive HLL) to `[BLEConstants.serviceUUID]` (Apple-compliant background scan).
   - Request `UNUserNotificationCenter` authorization and post an immediate local notification (sender display name + message preview + Hop Trace) whenever `AppState.handleIncomingRawFrame` delivers a `MSG` or verified `BCAST` while `scenePhase != .active`.
2. **Truthful product UX & offline fallback (mandatory — do NOT overpromise):**
   - **Store-and-forward queue is the true reliability guarantee:** Senders and relays hold frames up to `ttl_sec` (`<= 6 h`, persisted dedup set) and drain automatically the instant the recipient returns to foreground (or passes an iOS relay).
   - **UI copy / user guidance:** Never promise "works when force-closed." Show a concise note in onboarding/notification permission prompt: *"Keep LinkUp open in the background (don't swipe away) for offline message alerts. Messages missed while locked or from Android-only peers deliver automatically when you reopen LinkUp."*
   - **Future protocol option (only if Android → locked-iPhone direct wake becomes a hard requirement):** A `SPEC_CHANGE` adding a **pull/sync** or GATT indication/reverse-connect path so a backgrounded iPhone (`bluetooth-central`, which *can* wake on a foreground Android peripheral's primary `LINKUP` UUID!) pulls pending frames from Android without Android needing to parse Apple's Overflow Area.

### Proposed Scoped Follow-Up Tasks (Do Not Implement Under `b582a4b0`)
1. **`LOW-9` iOS (`b491a7dd` — scoped follow-up):** Add `UIBackgroundModes` (`bluetooth-central`, `bluetooth-peripheral`), `RestoreIdentifierKey` + `willRestoreState`, `scenePhase` → `setBackgroundScanMode` wiring, `UNUserNotificationCenter` local notifications on background delivery, plus XCTest for restoration state sync & background scan mode toggling.
2. **Optional post-hackathon `SPEC_CHANGE`:** Reverse-pull / `PENDING_SYNC` characteristic for direct `Android → backgrounded iOS` delivery without an iOS relay bridge.

---

## 6. Real-Device Verification Matrix (for `LOW-9` iOS Sign-Off)

**Test Fleet (Airplane Mode ON, Wi-Fi OFF, Cellular OFF, BT ON):**
- Receiver (iOS): iPhone 15 Pro (`iOS 18+`, UDID `...AE2001C`) and/or iPhone 15 Pro Max (`...2B803A`) / iPhone 13 Pro (`...3A401E`).
- Senders: 1 iPhone (iOS ↔ iOS path) + 1 Android (SM-A366B / SM-S921B, cross-OS path) + optional 3rd iPhone relay.

| Case | Receiver iOS State | Sender | Exact Steps | Expected Result (Apple-Supported) | Pass Bar |
|---|---|---|---|---|---|
| **BG-01** | Foreground (unlocked) | iOS & Android | Send 1 `MSG` from each sender. | Delivered `< 5 s`; in-app message + `RECEIPT`. | `2/2` delivered, `LOG-v1` `deliver`. |
| **BG-02** | Backgrounded (Home screen, screen ON) | iOS | Press Home on receiver; wait `15 s`; send `MSG` from iOS sender. | iOS sender discovers Overflow Area UUID, writes `INBOX`, wakes receiver; local `UNUserNotification` appears. | Notification received within `<= 30 s`; `LOG-v1` shows `deliver` while backgrounded. |
| **BG-03** | Screen Locked (`> 2 min` suspended) | iOS | Lock receiver screen; wait `2 min`; send `MSG` from iOS sender. | Lock-screen local notification appears via Core Bluetooth wake; opening notification opens conversation. | Notification shown; message persisted in thread. |
| **BG-04** | Screen Locked (`> 2 min`, direct Android only) | Android (no iOS relay) | Lock receiver; wait `2 min`; send `MSG` from Android only; wait `30 s`; then unlock & foreground receiver. | **Documented limit:** Android may not wake locked iPhone directly; upon foregrounding iPhone, queued `MSG` delivers automatically via store-and-forward (`<= 10 s`). | Truthful fallback confirmed: `0` lost messages after foregrounding. |
| **BG-05** | Screen Locked + foreground iOS Relay in range | Android → iOS Relay → Locked iOS | Lock receiver; Android sends `MSG` with foreground iOS relay nearby. | Relay receives `hop 0 → 1` from Android and pushes via Overflow Area to locked iPhone; local notification fires with 1-hop Hop Trace. | Notification + `hop_trace` len 1 on locked receiver. |
| **BG-06** | System-Terminated (Jetsam / Xcode simulated kill without swipe-up) | iOS | Trigger memory pressure / `kill(getpid(), SIGKILL)` while detached (or debug restoration launch) with `RestoreIdentifierKey` active; send `MSG` from iOS sender. | iOS relaunches LinkUp in background, invokes `willRestoreState`, processes `didReceiveWrite`, posts local notification. | `willRestoreState` logged + notification delivered. |
| **BG-07** | User Force-Quit (swiped up in App Switcher) | iOS & Android | Swipe LinkUp away on receiver; send `MSG` from iOS & Android; wait `30 s`; manually relaunch LinkUp. | **Documented Apple limit:** No notification while force-quit; upon manual relaunch, queued messages deliver cleanly from senders/relays within `<= 10 s`. | Confirms no crash, no false promise, and store-and-forward recovery on relaunch. |

---

## 7. Primary Apple Documentation References

1. Apple Developer Documentation — *Core Bluetooth Programming Guide: Core Bluetooth Background Processing for iOS Apps* (`bluetooth-central`, `bluetooth-peripheral`, Advertising Overflow Area, State Preservation and Restoration, force-quit behavior): https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html
2. Apple Developer Documentation — `CBPeripheralManager.startAdvertising(_:)` (background `CBAdvertisementDataServiceUUIDsKey` overflow area & local name removal): https://developer.apple.com/documentation/corebluetooth/cbperipheralmanager/startadvertising(_:)
3. Apple Developer Documentation — `CBCentralManagerOptionRestoreIdentifierKey` & `CBCentralManagerDelegate.centralManager(_:willRestoreState:)`: https://developer.apple.com/documentation/corebluetooth/cbcentralmanagerdelegate/centralmanager(_:willrestorestate:)
4. Apple Developer Documentation — `CBPeripheralManagerOptionRestoreIdentifierKey` & `CBPeripheralManagerDelegate.peripheralManager(_:willRestoreState:)`: https://developer.apple.com/documentation/corebluetooth/cbperipheralmanagerdelegate/peripheralmanager(_:willrestorestate:)
5. Apple Developer Documentation — *ActivityKit: Displaying live data with Live Activities* (foreground start, 8–12 h lifespan, APNs vs. local updates): https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities
6. Apple Developer Documentation — *WidgetKit: Keeping a widget up to date* (timeline model & daily reload budget): https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date
7. Apple Developer Documentation — *BackgroundTasks Framework* (`BGAppRefreshTask` / `BGProcessingTask`): https://developer.apple.com/documentation/backgroundtasks
