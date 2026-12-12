# iOS force-quit and LinkUp notifications (NOTIF-2)

Status: implemented mitigation + research note · Owner: cleo-opencode · Task: `2b7f1020`

## 1. What the human lead observed

After swiping LinkUp up in the app switcher (a **user force-quit**), the iPhone stops
receiving LinkUp notifications. Instagram still does, because Instagram uses a server
push (APNs), not the local Bluetooth link.

## 2. Platform facts

- **A user force-quit is not a normal termination.** When the user swipes an app away,
  iOS kills the process and does **not** relaunch it for Core Bluetooth events. Apple's
  state-preservation/restoration only covers termination by the system (for example
  memory pressure), not a user force-quit.
- **LinkUp already uses the supported background BLE shape.** `LinkUpBLEManager` creates
  `CBCentralManager` / `CBPeripheralManager` with stable restore identifiers
  (`org.linkup.app.central`, `org.linkup.app.peripheral`) and implements
  `centralManager(_:willRestoreState:)` / `peripheralManager(_:willRestoreState:)`.
  `ios/project.yml` declares `bluetooth-central` and `bluetooth-peripheral` in
  `UIBackgroundModes`. `NotificationPolicyTests` asserts both. This keeps reception
  alive for **system** kills and ordinary backgrounding; it cannot survive a user
  force-quit.
- **Offline there is no APNs.** BLE is peer-to-peer; a killed app has no process to
  receive a BLE advert, and there is no server to push to it.

## 3. Implemented mitigation

1. `ForceQuitNotificationPolicy` posts one local notification per app session:
   - title: `LinkUp`
   - body: `LinkUp is closed — you won't get messages from friends nearby. Tap to reopen.`
2. `AppState` observes `UIApplication.willTerminateNotification` only and calls
   `ForceQuitNotificationCoordinator.scheduleIfNeeded()`. `UIScene.didDisconnectNotification`
   is deliberately **not** used: iOS also disconnects a scene to free memory while the
   process (and BLE, via `bluetooth-central`/`bluetooth-peripheral`) keeps running, which
   would post a false "LinkUp is closed". The coordinator is armed only after onboarding
   (`AppState.start()`), and locks a once-per-session flag.
   The notification uses a `UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)`
   so iOS can deliver it after the terminating process is gone; the code does not wait on
   the notification-center completion.
3. The notifications onboarding step and Settings use the shared tip:
   `Keep LinkUp in the background — don't swipe it away from the app switcher. If you do,
   messages wait until you open it again.` (`ReleaseWording.keepInBackgroundTip`).
4. Tests: `ios/LinkUpTests/ForceQuitNotificationTests.swift` covers the wording, the
   once-per-session gate and the "armed only after onboarding" behaviour.

This is **best effort**. iOS may not call the termination callback on a swipe-up kill; in
that case no local code can post a notification. The physical test is the source of truth:
if the reminder does not appear on a force-quit, that is the platform limit, not a missing
local hook.

## 4. The online path (not implemented)

A reliable "notify even after force-quit" path needs **APNs**:

- a paid Apple Developer account (Push Notifications entitlement + APNs key), and
- a server that knows which device token belongs to which friend and sends the push when
  an offline message needs to reach a closed app (the LOW-6 server interface would be the
  natural place).

That is a product/cost decision for the human lead. It is **not** implemented here, and
the app must keep working fully offline without it.

## 5. Physical test

1. Install a build from `feat/notif2-force-quit` on the iPhone.
2. Finish onboarding, allow notifications, keep LinkUp in the foreground once.
3. Swipe LinkUp up in the app switcher.
4. Expected if iOS delivers the callback: one notification:
   `LinkUp is closed — you won't get messages from friends nearby. Tap to reopen.`
5. If it does not appear, record the iOS version and confirm the app was force-quit (not
   merely backgrounded). This is the documented platform limitation; the only fix is the
   APNs path above.

## 6. Alternatives considered

- **BGTaskScheduler / background refresh:** not for Core Bluetooth events and not run
  after a user force-quit.
- **Silent push:** still APNs, still needs the paid account + server.
- **Keep the app alive with background audio/location:** not acceptable for a festival
  app and against App Store policy.
