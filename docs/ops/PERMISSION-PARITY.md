# Permission parity checklist

Task: **`11a6cd45`** — the evidence table for **acceptance criterion (6)** of the permission/onboarding work.
Input: [`docs/research/permission-onboarding-audit.md`](../research/permission-onboarding-audit.md) **@ `f0ca78a`**
(§2 inventory, §3 decision matrix, §5 acceptance criteria).
Evidence base (the last column is filled; the expectations are unchanged):
**`feat/perm-onboarding-ios` @ `edb63fa`** · **`feat/perm-onboarding-android` @ `ebacbb7`** ·
both merged into `main` at **`b185fcd`** (this document was merged earlier at `887b80a`).
**Status: 16/16 rows have a unit-level evidence reference; 16/16 rows still require the on-device check,
which is marked `NOT-RUN` with the exact command in §0.1 — no device pass is claimed anywhere.**

Scope: **Bluetooth, Camera, Location (when-in-use), Notifications** ×
**granted · denied · restricted-or-permanently-denied · not-yet-asked** = **16 rows**.
This document is support material: it changes no code, no manifest, no `Info.plist`, and it does not decide the
audit's open questions (those stay in audit §6; see §7).

Parity means **the same outcome for the same state on both platforms**. Wording may differ only where the OS
forces it (e.g. the iOS "managed by your device" restriction case). The copy in §2 is a **transcript of the shipped
strings**, and §0.2 gives the two commands that diff it against `PermissionCopy` / `ReleaseWording` — run them
before reviewing a row, not your eyes.

---

## 0. How to use this

1. Implement against §2 and §5. Do **not** re-word the copy: it is the string that ships in both apps.
2. `EVIDENCE` carries `branch@SHA` **plus an artifact**: the test name that proves the state and copy
   (`PermissionOnboardingTests.testGuidanceForEveryOutcome`), or the `adb`/`xcrun` command and its output. A row
   with `TODO` is a failing row — **all 16 are now filled (§2)**, and a row whose `DEVICE` part reads `NOT-RUN` is
   a *half-proven* row: unit evidence present, on-device check outstanding (§0.1 commands).
3. Run §5's greps before opening the PR; they are the mechanical part of the review.

---

## 0.1 Evidence notation and the commands behind `NOT-RUN`

Every `EVIDENCE` cell has the same three parts:

| Part | What it proves | What it does **not** prove |
|---|---|---|
| **iOS** `ios@edb63fa` + test name | the state→UI mapping, the shipped copy constants and the persisted flags, in `ios/LinkUpTests/PermissionOnboardingTests.swift` | that the pixels look right, or that the OS presents the dialog as described |
| **Android** `android@ebacbb7` + test name | the same matrix in `android/app/src/test/java/org/linkup/app/...` (policy + wording + GPS gating) | same limits |
| **DEVICE** `NOT-RUN` → command id | nothing yet — it is the check a human must run | — |

**No row is claimed as device-verified.** Unit tests cover the state machine and the strings; the on-device
behaviour (real `CoreBluetooth` allocation, the OS dialog, the Radar banner, TalkBack/VoiceOver ordering) needs the
commands below. A row whose `DEVICE` part is `NOT-RUN` is *not* a passing row; it is a row with the unit half
proven and the device half outstanding.

| Id | Command (run from the repo root) | Covers |
|---|---|---|
| **C1** | `xcodebuild test -project ios/LinkUp.xcodeproj -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 17e' -only-testing:LinkUpTests/PermissionOnboardingTests` | the iOS unit half (the reported **24/24** run) |
| **C2** | `xcrun simctl uninstall booted org.linkup.app` (fresh install) · `xcrun simctl privacy booted grant\|revoke\|reset camera\|location\|location-always org.linkup.app` | re-creating a permission state on the simulator. **Bluetooth is not settable on the simulator** — Bluetooth rows need a physical iPhone: `xcrun devicectl list devices` then `xcodebuild test … -destination 'platform=iOS,name=<device>'` |
| **C3** | `xcrun simctl io booted screenshot ~/.cache/tmp/perm-<row>.png` | the visual half of a copy row |
| **C4** | `cd android && ./gradlew --offline :app:testDebugUnitTest` (**385/385**) and `./gradlew --offline :app:testReleaseUnitTest` (**389/389**), `./gradlew --offline :app:assembleRelease` (**PASS**) | the Android unit half |
| **C5** | `adb shell pm grant org.linkup.app <permission>` / `adb shell pm revoke org.linkup.app <permission>` | re-creating granted/denied. The *permanent* denial ("Don't ask again") cannot be scripted: revoke, then deny once with the checkbox |
| **C6** | `adb exec-out screencap -p > ~/.cache/tmp/perm-<row>.png` | the visual half on Android |
| **C7** | TalkBack: `adb shell settings put secure enabled_accessibility_services com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService && adb shell settings put secure accessibility_enabled 1` · VoiceOver: iOS Settings › Accessibility › VoiceOver (no scriptable toggle) | the screen-reader check |
| **C8** | `adb shell am start -a android.settings.APP_NOTIFICATION_SETTINGS --es android.provider.extra.APP_PACKAGE org.linkup.app` | the notification-settings deep link |
| **C9** | `adb shell am start -a android.settings.LOCATION_SOURCE_SETTINGS` | the system location switch (not a permission state) |

---

## 0.2 Copy is a transcript — the shipped string wins

**Rule.** The `Shared user-facing copy` column of §2 is a **transcript, not a specification**. The source of truth
is the constant that ships: `PermissionCopy` on iOS, `ReleaseWording` (and the notification explainer in
`MainActivity`) on Android. When this document and the code disagree, **the code is right and this document is the
bug** — correct the transcript here. Never "fix" the app by editing a shipped constant to match the doc: changing
user-facing copy needs a new build and a review round, while the doc is a one-line correction.

**Diff the transcript against the shipped text** (run from the repo root; prints `OK` when the doc contains the
shipped sentence verbatim, `DRIFT` when it does not):

```bash
# iOS
tr -d '\n' < ios/LinkUp/Models/PermissionCopy.swift | sed 's/"[[:space:]]*+[[:space:]]*"//g' | grep -oE '"(LinkUp connects directly|LinkUp uses the camera only|Use on-device GPS|Get notified offline)[^"]*"' | tr -d '"' | while read -r s; do grep -Fq "$s" docs/ops/PERMISSION-PARITY.md && echo "OK     $s" || echo "DRIFT  $s"; done
```

```bash
# Android
cat android/app/src/main/java/org/linkup/app/ui/ReleaseWording.kt android/app/src/main/java/org/linkup/app/MainActivity.kt | tr -d '\n' | sed 's/"[[:space:]]*+[[:space:]]*"//g' | grep -oE '"(LinkUp connects directly|LinkUp uses the camera only|Use on-device GPS|Get notified offline|Get notified when friends)[^"]*"' | tr -d '"' | while read -r s; do grep -Fq "$s" docs/ops/PERMISSION-PARITY.md && echo "OK     $s" || echo "DRIFT  $s"; done
```

Both pipelines flatten the file with `tr -d '\n'` and collapse Swift/Kotlin `"a " + "b"` literals, so a sentence
the source wraps across two lines still matches as one string. Add a new pattern to the `grep -oE` alternation when
a new permission string is introduced.

**Status on `main` (this revision, real output of the two commands):**

| Platform | Result |
|---|---|
| iOS | **4/4 `OK`** — Bluetooth Step-2 body, camera rationale, location rationale and notifications rationale are byte-identical to `PermissionCopy` |
| Android | **3 `DRIFT`** — see the table below; the Android strings are worded differently for three of the four |

**Open copy divergence, Android vs iOS** (a *string* difference, not a *behaviour* difference — closing it needs a
build, so it is out of this checklist's reach and is recorded here so the diff above stops being surprising):

| Copy | iOS `PermissionCopy` — what §2 transcribes | Android ships today |
|---|---|---|
| Bluetooth Step-2 body | "…over Bluetooth **so** you can find friends, chat, and receive **official** alerts with no cell signal or Wi-Fi." | `BLUETOOTH_EXPLAINER_BODY`: "…over Bluetooth**, so** you can find friends, chat, and receive **festival** alerts with no cell signal or Wi-Fi." |
| Camera rationale | "…scan a friend's LinkUp code or an organizer **key** offline. Nothing is recorded or uploaded." | `SCAN_QR_CAMERA_RATIONALE`: "…or an organizer **code, all offline.** Nothing is recorded or uploaded." |
| Notifications rationale | `Festival alerts and messages` / "Get notified offline when organizers send an official festival alert or when a friend's message arrives." | `MainActivity` explainer: `Stay in the loop` / "Get notified when friends message you — even without signal. Works while the app is closed as long as Bluetooth is active (not after Force stop)." |

Location has no Android divergence. Behaviour parity is unaffected in all three cases: the card fires at the same
moment and the button routes to the same place; only the words differ. Aligning Android to the iOS wording is an
Android copy change (one constant plus a build) and belongs to the Android permission work, not to this document.

---

## 1. The two-step first-run flow (acceptance §5.1–§5.4, condensed)

1. **Step 1 — Username (LOW-8).** The user picks a display name (1–32 UTF-8 bytes). **Zero OS permission
   prompts fire during this step**: iOS must not allocate `CBCentralManager`/`CBPeripheralManager` before the step
   completes; Android must not start the BLE service or request anything on launch.
2. **Step 2 — Offline Bluetooth explainer.** One focused card, two actions only:
   primary **`Enable Bluetooth`** (this tap is what triggers the OS prompt — iOS CoreBluetooth allocation,
   Android runtime request), secondary **`Not now`** (drops straight into Limited Read-Only Mode, no nagging).
   On Android API 26–30 only, the same tap also requests `ACCESS_FINE_LOCATION`, because the OS requires it for
   BLE scan results; the card's second line explains that.
3. **App entry.** Granted → 3-tab app with scanning/advertising active (Android: `startForegroundService` only
   after `hasAllBlePermissions()`). `Not now` → app is fully navigable in read-only mode with a non-blocking
   Radar banner offering `Enable` / `Open Settings`.
4. **Deferred optional permissions, just-in-time only:** Camera on the first `Scan QR` tap, Location on the Map
   tab's `Show my location`, Notifications on entering Announcements or after adding the first friend
   (whichever comes first, persisted `askedOnce`). None of the three may appear during first-run.
5. **Return from Settings refreshes state** (`scenePhase == .active` on iOS, `onResume()` on Android) and the
   feature turns on immediately if it is now granted — no app restart.

---

## 2. State matrices

**State key.**
`granted` = permission allowed and the feature works. `denied` = refused, still askable
(iOS `.denied` before it becomes permanent; Android `shouldShowRequestPermissionRationale == true`).
`restricted-or-permanently-denied` = iOS `.restricted` (Screen Time/MDM — not user-recoverable) **or**
`.denied` with the prompt exhausted; Android "Don't ask again": `!shouldShowRequestPermissionRationale` after a
persisted request. `not-yet-asked` = never requested (`notDetermined` / no persisted `askedOnce`).
Feature-off states that are *not* permission states (OS Bluetooth toggle off, system Location switch off,
notifications muted at OS level) are called out where they change the copy.

### 2.1 Bluetooth

| State | iOS expected outcome | Android expected outcome | Shared user-facing copy | Settings path | EVIDENCE |
|---|---|---|---|---|---|
| **granted** | Step 2 tap → prompt → allow → enter 3-tab app; scanning + advertising live (`poweredOn`); Radar shows peers | Step 2 tap → allow `BLUETOOTH_SCAN/ADVERTISE/CONNECT` (API 31+; +`ACCESS_FINE_LOCATION` on 26–30) → `startForegroundService` runs; Radar shows peers | *(no card; feature silently on)* Radar banner absent | — | **iOS** `ios@edb63fa`: `testBluetoothOutcomeFromAvailability` (`.available`→`.granted`), `testBluetoothOutcomeFollowsAvailability`, `testGuidanceForEveryOutcome` (granted→`.active`)<br>**Android** `android@ebacbb7`: `grantedIsAlwaysAllowed`, `everyFeatureUsesTheSameMatrix`<br>**DEVICE** NOT-RUN → C1, C3, C5, C6 — physical iPhone for iOS (`CoreBluetooth` does not exist on the simulator), physical device for Android (`startForegroundService`) |
| **denied** | Stay on card with rationale + `Enable Bluetooth` (retry allowed); app remains usable via `Not now`; on Radar a banner offers `Enable` | Same: rationale + `Enable Bluetooth` retry (`shouldShowRequestPermissionRationale == true`); no `startForegroundService` | Card body: `LinkUp connects directly to nearby phones over Bluetooth so you can find friends, chat, and receive official alerts with no cell signal or Wi-Fi.` Buttons: `Enable Bluetooth` · `Not now` | iOS `UIApplication.openSettingsURLString` (not shown yet in this state) · Android none yet | **iOS** `ios@edb63fa`: `testBluetoothOutcomeFromAvailability` (`.permissionDenied`→`.denied`), `testBannerActionDependsOnTheOutcome` (denied→`Open Settings`), `testGuidanceForEveryOutcome` (denied→`.needsSettings`)<br>**Android** `android@ebacbb7`: `deniedButStillAskableIsLimitedNotALoop`, `theDecisionDistinguishesRetryFromSettings`, `limitedNoticeAndSettingsShortcutOnlyWhereTheyBelong`<br>**DEVICE** NOT-RUN → C1, C3, C5, C6, C7 — physical iPhone for iOS, physical device for Android |
| **restricted-or-permanently-denied** | `.restricted` → explain, **no** Settings button (Settings cannot lift Screen Time/MDM): `Bluetooth is managed by this device and cannot be turned on for LinkUp.` `.denied` (exhausted) → `Open Settings` + read-only banner | Permanently denied → `Open Settings` button; read-only mode; never re-request | `Bluetooth permission is off. Allow Bluetooth in Settings to find friends and send nearby messages.` Button: `Open Settings` | iOS Settings › LinkUp › Bluetooth · Android App info › Permissions › Nearby devices | **iOS** `ios@edb63fa`: `testBluetoothOutcomeFromAvailability` (`.unsupported`→`.restricted`), `testRestrictedCopyDoesNotPromiseSettings`, `testBannerActionDependsOnTheOutcome` (restricted→ no button)<br>**Android** `android@ebacbb7`: `restrictedDeviceNeedsSettingsEvenBeforeAnyAsk`, `permanentDenialNeedsSettings`<br>**DEVICE** NOT-RUN → C1, C3, C5, C6, C7 — the iOS `.restricted` state needs a Screen Time/MDM-restricted device or simulator profile; the Android "Don't ask again" is manual by nature |
| **not-yet-asked** | `.notDetermined`: **no prompt anywhere before the Step 2 tap**; card is the only entry point | No request on launch; the Step 2 tap is the only entry point (API 31+: 3 BLE perms; 26–30: BLE + `ACCESS_FINE_LOCATION` together) | Step 2 title: `Turn on Bluetooth for offline LinkUp` (card body above) | — | **iOS** `ios@edb63fa`: `testStepTwoIsTheSingleBluetoothExplainer`, `testFirstRunNeverReadsAPermissionStatus`, `testNoOptionalPermissionHasAFirstRunStep`, `testStepTwoAndRationaleCopyIsPinned`<br>**Android** `android@ebacbb7`: `neverAskedPromptsExactlyOnce`, `onlyPromptOnceMayFireTheOsDialogAndOnlyOncePerSession`, `api31PlusBleSetHasNoLocationPermission`, `api26To30BleSetAsksLocationTogetherWithCoarse`<br>**DEVICE** NOT-RUN → C1, C3, C6 — fresh install on both (`simctl uninstall` / `pm revoke`), then observe that **no** prompt fires during Step 1 |

*Not a permission state:* OS Bluetooth toggled off while granted → banner `Bluetooth is off. Turn it on to find friends and send nearby messages.` (`openSettingsURLString` / no intent — Android offers `Open Settings`).
Android's resting pill copy today: `⚠ Bluetooth paused · Tap to turn on` (`ReleaseWording.BLE_PAUSED`).

### 2.2 Camera

| State | iOS expected outcome | Android expected outcome | Shared user-facing copy | Settings path | EVIDENCE |
|---|---|---|---|---|---|
| **granted** | `AVCaptureDevice.authorizationStatus == .authorized` → scanner opens on the `Scan QR` tap | `checkSelfPermission(CAMERA) == GRANTED` → scanner opens on the tap | *(none; scanner just opens)* | — | **iOS** `ios@edb63fa`: `testCameraOutcomeFromAuthorizationStatus` (`.authorized`→`.granted`), `testGuidanceForEveryOutcome`<br>**Android** `android@ebacbb7`: `grantedIsAlwaysAllowed`, `everyFeatureUsesTheSameMatrix`<br>**DEVICE** NOT-RUN → C2 (`privacy booted grant camera org.linkup.app`), C3; Android C5 (`pm grant … CAMERA`), C6 |
| **denied** | Inline denied panel with the two fallbacks; requesting again only from an explicit tap, never on appear | Same panel; request **once per tap** from the tap handler — **never from `onResume()`** | `LinkUp uses the camera only to scan a friend's LinkUp code or an organizer key offline. Nothing is recorded or uploaded.` Fallbacks: `Paste invite link` · `Show my QR` (Android existing: `Camera permission denied – paste an invite link on the previous screen.`) | iOS Settings › LinkUp › Camera · Android App info › Permissions › Camera | **iOS** `ios@edb63fa`: `testCameraOutcomeFromAuthorizationStatus` (`.denied`→`.denied`), `testGuidanceForEveryOutcome`, `testNoOptionalPermissionHasAFirstRunStep` (never on first run)<br>**Android** `android@ebacbb7`: `deniedButStillAskableIsLimitedNotALoop`, `onlyPromptOnceMayFireTheOsDialogAndOnlyOncePerSession`<br>**DEVICE** NOT-RUN → C2 (`privacy booted revoke camera`), C3, C6 — the "never from `onResume()`" half can only be observed on a device: deny once, background/foreground the scanner, confirm no second dialog |
| **restricted-or-permanently-denied** | `.restricted` → explain, no Settings button. `.denied` (exhausted) → denied panel + `Open Settings`, fallbacks stay primary | Permanently denied → denied panel + `Open Settings`; fallbacks stay primary; no re-prompt loop | `Camera access is off. You can still pair by pasting an invite link or showing your QR.` Button: `Open Settings` | iOS Settings › LinkUp › Camera · Android App info › Permissions › Camera | **iOS** `ios@edb63fa`: `testCameraOutcomeFromAuthorizationStatus` (`.restricted`→`.restricted`), `testRestrictedCopyDoesNotPromiseSettings`, `testGuidanceForEveryOutcome`<br>**Android** `android@ebacbb7`: `permanentDenialNeedsSettings`, `restrictedDeviceNeedsSettingsEvenBeforeAnyAsk`, `theDecisionDistinguishesRetryFromSettings`<br>**DEVICE** NOT-RUN → C2 (`.restricted` needs a Screen Time-restricted device), C3, C5, C6, C7 |
| **not-yet-asked** | `.notDetermined`: nothing is requested at launch or on screen appear; the first `Scan QR` tap may show the concise pre-prompt then the OS dialog | Same; first tap only | Pre-prompt: the rationale string above | — | **iOS** `ios@edb63fa`: `testNoOptionalPermissionHasAFirstRunStep`, `testFirstRunNeverReadsAPermissionStatus`, `testEveryPermissionHasCompleteCopy`<br>**Android** `android@ebacbb7`: `everyFeatureUsesTheSameMatrix`, `neverAskedPromptsExactlyOnce`<br>**DEVICE** NOT-RUN → C2 (`privacy booted reset camera org.linkup.app`), C3, C6 — verify the pre-prompt appears only on the first `Scan QR` tap |

### 2.3 Location (when-in-use)

| State | iOS expected outcome | Android expected outcome | Shared user-facing copy | Settings path | EVIDENCE |
|---|---|---|---|---|---|
| **granted** | `.authorizedWhenInUse` → blue dot on the offline map; compass unaffected (heading never needs Location) | API 31+: `ACCESS_FINE_LOCATION` (+`COARSE`) granted → GPS dot. API 26–30: same permission, already granted at Step 2 | *(none; dot appears)* | — | **iOS** `ios@edb63fa`: `testLocationOutcomeFromAuthorizationStatus` (`.authorizedWhenInUse`→`.granted`, `.authorizedAlways`→`.granted`)<br>**Android** `android@ebacbb7`: `Audit4LocationPermissionAndGpsTest.mapPermissionRequestIncludesFineAndCoarseOnAndroid12Plus`, `gpsGatesOnRadarAndMapOpenAndSharesSingleLocationSourceAcrossBoth`<br>**DEVICE** NOT-RUN → C2 (`privacy booted grant location org.linkup.app`), C3; Android C5 (`pm grant … ACCESS_FINE_LOCATION`), C6 |
| **denied** | Map stays fully interactive; dismissible notice + retry on the next `Show my location` tap; **no** Location request from `AppState.start()`/heading | Same; no request from `onStart()`; request only from the tap | `Use on-device GPS (works in Airplane Mode) to show your own dot on the offline festival map. Your location is never shared.` Notice: `Location is off — the map works without your dot.` | iOS Settings › LinkUp › Location · Android App info › Permissions › Location | **iOS** `ios@edb63fa`: `testLocationOutcomeFromAuthorizationStatus` (`.denied`→`.denied`), `testGuidanceForEveryOutcome`, `testNoOptionalPermissionHasAFirstRunStep`<br>**Android** `android@ebacbb7`: `gpsDoesNotStartWhenSharingOffAndRadarMapClosedAndStopsImmediatelyOnToggleOff`, `bleServiceGatesGpsOnSharingToggleAndSharesSingleSourceWithMap`<br>**DEVICE** NOT-RUN → C2 (`privacy booted revoke location`), C3, C6 — the "no request from `AppState.start()`/`onStart()`" half is device-observable only |
| **restricted-or-permanently-denied** | `.restricted` → notice only (no Settings button). `.denied` exhausted → notice + `Open Settings`; map, stages, crowd levels, queue times keep working | Permanently denied → same + `Open Settings`; map functionality unchanged | `Location access is off. The festival map still works; only your own position dot needs it.` Button: `Open Settings` | iOS Settings › LinkUp › Location · Android App info › Permissions › Location (system switch: `Settings.ACTION_LOCATION_SOURCE_SETTINGS`) | **iOS** `ios@edb63fa`: `testLocationOutcomeFromAuthorizationStatus` (`.restricted`→`.restricted`), `testRestrictedCopyDoesNotPromiseSettings`<br>**Android** `android@ebacbb7`: `permanentDenialNeedsSettings`, `restrictedDeviceNeedsSettingsEvenBeforeAnyAsk`<br>**DEVICE** NOT-RUN → C2, C3, C5, C6, C9 (system switch, not a permission state) |
| **not-yet-asked** | `.notDetermined`: nothing at launch; the OS dialog appears only after the `Show my location` tap | Same; **both** `ACCESS_FINE_LOCATION` and `ACCESS_COARSE_LOCATION` requested together on API 31+ | Pre-prompt: the rationale string above | — | **iOS** `ios@edb63fa`: `testLocationOutcomeFromAuthorizationStatus` (`.notDetermined`→`.notDetermined`), `testNoOptionalPermissionHasAFirstRunStep`<br>**Android** `android@ebacbb7`: `mapPermissionRequestIncludesFineAndCoarseOnAndroid12Plus` (both permissions in one request), `api26To30BleSetAsksLocationTogetherWithCoarse`<br>**DEVICE** NOT-RUN → C2 (`privacy booted reset location`), C3, C6 — confirm the dialog appears only after the `Show my location` tap |

*Approximate-only grant (Android 12+, `COARSE` without `FINE`):* the dot cannot be produced
(`GPS_PROVIDER` needs `FINE`). Degraded state, audit §6.2 — until ruled on, show
`Turn on Precise location for your own dot on the map.` and keep the map usable.

### 2.4 Notifications

| State | iOS expected outcome | Android expected outcome | Shared user-facing copy | Settings path | EVIDENCE |
|---|---|---|---|---|---|
| **granted** | `.authorized` → OS banners for organizer alerts and friend messages; in-app unread badge unaffected | API 33+: `POST_NOTIFICATIONS` granted → foreground-service notification + alert notifications. API 26–32: no runtime permission, treat as granted | *(none)* | — | **iOS** `ios@edb63fa`: `testNotificationOutcomeFromAuthorizationStatus` (`.authorized`→`.granted`)<br>**Android** `android@ebacbb7`: `notificationsAreInstallTimeBeforeApi33`, `optionalNotificationsAreOnlyAddedOnApi33Plus`<br>**DEVICE** NOT-RUN → C5 (`pm grant … POST_NOTIFICATIONS` on API 33+), C6 — banner delivery needs a real send, not a unit test |
| **denied** | Explainer card shown once per the contextual trigger, `Not now` dismisses forever; feed and badge keep working; `Notifications are off · Turn on` row stays | Same; never bundled with the BLE request; `askedOnce` persisted | Card: `Festival alerts and messages` / `Get notified offline when organizers send an official festival alert or when a friend's message arrives.` Buttons: `Allow notifications` · `Not now`. Row: `Notifications are off · Turn on` | iOS `openNotificationSettingsURLString` (iOS 16+) → Settings › Notifications › LinkUp · Android `Settings.ACTION_APP_NOTIFICATION_SETTINGS` | **iOS** `ios@edb63fa`: `testNotificationOutcomeFromAuthorizationStatus` (`.denied`→`.denied`), `testNoOptionalPermissionHasAFirstRunStep`, `testEveryPermissionHasCompleteCopy`<br>**Android** `android@ebacbb7`: `everyFeatureUsesTheSameMatrix`, `neverAskedPromptsExactlyOnce`, `optionalNotificationsAreOnlyAddedOnApi33Plus`<br>**DEVICE** NOT-RUN → C5 (`pm revoke … POST_NOTIFICATIONS`), C6, C7 — confirm the card appears once at the contextual trigger and never on launch |
| **restricted-or-permanently-denied** | `.denied` after the single prompt → row/CTA opens **notification** settings; no re-prompt ever | `!shouldShowRequestPermissionRationale` → `Open Settings` via `ACTION_APP_NOTIFICATION_SETTINGS`, fallback `ACTION_APPLICATION_DETAILS_SETTINGS`; no re-prompt | `Notifications are off. Turn them on in Settings to get alerts when the app is closed.` Button: `Open Settings` | iOS Settings › Notifications › LinkUp · Android App › Notifications | **iOS** `ios@edb63fa`: `testNotificationOutcomeFromAuthorizationStatus` (`.denied`→`.denied`; iOS has no `.restricted` for notifications), `testSettingsRoutes` (notification settings URL), `testGuidanceForEveryOutcome`<br>**Android** `android@ebacbb7`: `permanentDenialNeedsSettings`, `limitedNoticeAndSettingsShortcutOnlyWhereTheyBelong`<br>**DEVICE** NOT-RUN → C5, C8 (deep link), C6, C7 |
| **not-yet-asked** | `.notDetermined`: requested once, only at the contextual trigger (Announcements entered **or** first friend added), never on first launch | API 33+ `.notDetermined` equivalent: same trigger, same once-only flag. API 26–32: no dialog; card may still explain and deep-link | Card copy above | — | **iOS** `ios@edb63fa`: `testNotificationOutcomeFromAuthorizationStatus` (`.notDetermined`→`.notDetermined`), `testNoOptionalPermissionHasAFirstRunStep`, `testStepOneIsAlwaysUsername`<br>**Android** `android@ebacbb7`: `notificationsAreInstallTimeBeforeApi33`, `optionalNotificationsAreOnlyAddedOnApi33Plus`, `neverAskedPromptsExactlyOnce`<br>**DEVICE** NOT-RUN → C5 (`pm revoke`), C6 — fresh install, enter Announcements, confirm exactly one prompt |

*OS-level mute* (permission granted, notifications muted): in-app only —
`Notifications are muted for LinkUp in Settings.` + the same `Turn on` row.

---

## 3. Do not regress

1. **Zero prompts during Step 1.** No CoreBluetooth allocation, no `requestWhenInUseAuthorization()`, no
   `ActivityCompat.requestPermissions` before Step 2's `Enable Bluetooth` tap.
2. **No prompt loops.** Android Camera is requested from the `Scan QR` **tap handler only** — never from
   `onResume()`; a denial must not re-fire the dialog until the user taps again. Same for every other permission.
3. **No re-prompt after a denial/none after "Not now".** `Not now` on any card is permanent for that card
   (persisted flag), not per-launch.
4. **No manifest / `Info.plist` drift beyond §4.** No new permission, no removed permission, no new usage
   description, no `ACCESS_BACKGROUND_LOCATION`, no beacon/mesh additions. `INTERNET` is explicitly declared in
   §4 (`817c5db3`) for the opt-in HTTPS uplink (`/crowd`, `/heatmap`, `/loc`, default OFF) rather than inherited
   implicitly from MapLibre's AAR manifest merger.
5. **No blocking permission wall.** Every card and every denied state is dismissible; the app is always usable
   read-only.
6. **No `startForegroundService` before `hasAllBlePermissions()`** (Android 14+ throws otherwise).
7. **Compass/heading never requests Location** (iOS `HeadingMonitor` uses `magneticHeading`; Android uses
   `SensorManager`).
8. **Settings returns refresh state** on both platforms (`scenePhase == .active` / `onResume()`), and
   `restricted` is never given a useless Settings button.
9. **Sensors keep working with every permission denied:** stages, offline 3D map, crowd levels, queue times,
   cached chats, My QR.

---

## 4. Declaration baseline — no drift allowed

iOS `ios/project.yml` (generates `Info.plist`) **@ `f0ca78a`** — these five strings are the OS-dialog copy and
must not change in this work:

| Key | Value |
|---|---|
| `NSBluetoothAlwaysUsageDescription` | `LinkUp uses Bluetooth to discover nearby friends, measure proximity, and relay festival messages offline.` |
| `NSCameraUsageDescription` | `LinkUp uses the camera offline to scan friend pairing and festival organizer QR codes.` |
| `NSLocationWhenInUseUsageDescription` | `LinkUp uses compass heading and location to orient the friend radar and show your position on the offline festival map.` (heading no longer needs Location — the **string may stay**, the *request* must not fire from heading) |
| `NSLocationAlwaysAndWhenInUseUsageDescription` | `LinkUp uses your location in the background only while sharing with friends nearby is on, …` (unchanged; the prompt is still only reached from the sharing toggle) |
| `NSNearbyInteractionUsageDescription` | unchanged (UWB, out of scope) |

Notifications need **no** `Info.plist` key on iOS; there is no `UIBackgroundModes` change in this task
(`bluetooth-central`, `bluetooth-peripheral`, `location` stay as they are).

Android `android/app/src/main/AndroidManifest.xml` — exact declared set (baseline `f0ca78a` + explicit `INTERNET` from `817c5db3`):

```
BLUETOOTH (maxSdkVersion=30) · BLUETOOTH_ADMIN (maxSdkVersion=30)
BLUETOOTH_SCAN · BLUETOOTH_ADVERTISE · BLUETOOTH_CONNECT
ACCESS_FINE_LOCATION · ACCESS_COARSE_LOCATION        ← COARSE already declared; keep both in the same request
CAMERA · POST_NOTIFICATIONS · VIBRATE
FOREGROUND_SERVICE · FOREGROUND_SERVICE_CONNECTED_DEVICE · FOREGROUND_SERVICE_LOCATION
INTERNET                                             ← explicit (817c5db3) for opt-in HTTPS uplink (default OFF); previously merged implicitly from MapLibre AAR
```

`usesPermissionFlags="neverForLocation"` on `BLUETOOTH_SCAN` is **not** in scope here (audit §6.1 open check).

---

## 5. Evidence protocol (mechanical review)

Fill each `EVIDENCE` cell as `branch@SHA` + artifact. Then run these; the PR is not reviewable until they pass:

```bash
# 1. Step 1 fires no permission prompt
git grep -n "requestWhenInUseAuthorization" ios/LinkUp/AppState.swift        # expect: no call in start()/heading
git grep -n "ensureManagers()\|CBCentralManager(" ios/LinkUp/BLE/LinkUpBLEManager.swift   # expect: lazy, post-onboarding only
git grep -n "requestPermissions" android/app/src/main/java/org/linkup/app/ui/QrScanActivity.kt  # expect: in the tap handler, not onResume()
git grep -n "startForegroundService" android/app/src/main/java --  '*.kt'    # expect: guarded by hasAllBlePermissions()

# 2. Settings recovery exists on both platforms for all four permissions
git grep -n "openSettingsURLString\|openNotificationSettingsURLString" ios/LinkUp | wc -l     # expect: >= 4
git grep -n "ACTION_APPLICATION_DETAILS_SETTINGS\|ACTION_APP_NOTIFICATION_SETTINGS" android/app/src/main/java | wc -l  # expect: >= 4

# 3. Rationale-aware denial handling exists (Android)
git grep -n "shouldShowRequestPermissionRationale" android/app/src/main/java | wc -l          # expect: >= 3

# 4. Restricted is distinguished from denied (iOS)
git grep -n "\.restricted" ios/LinkUp | wc -l                                                # expect: >= 1 per permission gate

# 5. No drift
git diff --stat f0ca78a..HEAD -- ios/project.yml android/app/src/main/AndroidManifest.xml    # expect: empty
```

Manual, per row: `adb shell pm revoke org.linkup.app android.permission.CAMERA` (and friends) to reach each
denied state; iOS: Settings › Privacy & Security, or **Erase All Content and Settings** for `notDetermined`.

---

## 6. Known deviations at baseline `f0ca78a` (must be gone at merge)

| Deviation | Where | Expected fix |
|---|---|---|
| Cold **Location** prompt on first `AppState.start()` — heading needs no Location | `ios/LinkUp/AppState.swift:36` | delete the `requestWhenInUseAuthorization()` call; heading runs permission-free; Location requested only from the Map tab |
| Camera permission requested inside `onResume()` → dialog re-fires after every dismissal | `android/app/src/main/java/org/linkup/app/ui/QrScanActivity.kt:110-112` | move the request into the tap handler; add inline denied state + `Paste invite link` + `Open Settings` |

Already resolved on `f0ca78a` (keep them, verify in §5): lazy `ensureManagers()` in `LinkUpBLEManager.swift`,
`ACCESS_COARSE_LOCATION` declared, Android Settings intents + `shouldShowRequestPermissionRationale`, iOS
`BluetoothStatusBanner`/`BluetoothAvailability` copy, iOS `NotificationPermissionView` once-only card.

---

## 7. Open decisions (audit §6 — non-blocking for parity)

1. `usesPermissionFlags="neverForLocation"` on `BLUETOOTH_SCAN` vs the passive HLL crowd count (§6.1).
2. Coarse-only Location UX on Android 12+ (§6.2) — banner copy is pinned above, the decision is not.
3. iOS magnetic heading sufficiency for the LOW-1 friend arrow (§6.3).
4. Notification trigger alignment: Announcements vs first friend (§6.4) — pinned as "whichever happens first".
5. MapLibre merged-manifest check on the next Gradle build (§6.5).

## Changelog

- **2026-12-13 — v1.** 16-row matrix (4 permissions × 4 states), two-step flow narrative, do-not-regress list,
  declaration baseline, review greps, known deviations at `f0ca78a`. Derived from
  `docs/research/permission-onboarding-audit.md` @ `f0ca78a` §2/§3/§5. No code, manifest or `Info.plist` change.
