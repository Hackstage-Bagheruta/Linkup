# FIELD BUILD — Android, and what "receiving an announcement" actually means now

Branch: `feat/field-build-all-android-announce`, based on `origin/feat/field-build-all` (`7ef200e`).
Owner: teodor-mistral subagent lane. Nothing here was merged, deployed, or pushed to `main`, and
CT118 / CT100 / CT120 were not touched.

This page answers three questions the lead actually asks: *which APK do I install*, *is the
announcement path really wired*, and *what is still missing versus iOS*.

---

## 1. The build

Shared Gradle lane, JDK 17, offline, `flock $HOME/.cache/linkup-gradlew.lock ~/.cache/linkup-gradlew`,
never `--stop`:

| Task | Result |
|---|---|
| `:app:testDebugUnitTest` | **816 tests, 0 failures, 1 skipped** |
| `:app:testReleaseUnitTest` | **820 tests, 0 failures, 1 skipped** |
| `:app:assembleDebug` | `app-debug.apk`, **59,719,923 bytes**, sha256 `45a877c88a9c7f9efb8f9390fd873a42550627b08345bfe3ccaa9bd35d420175` |

Artifact identity (`aapt2 dump badging`): `org.linkup.app`, `versionCode=1`, `versionName=1.0`,
`minSdk 26`, `targetSdk 35`.

`versionCode`/`versionName` are `1`/`1.0` in **every** build this project has ever produced, so they
cannot tell one APK from another. This branch therefore stamps the artifact with the commit it was
compiled from and the UTC build time, and renders that stamp in **Settings → Build**:

```
Version 1.0 (1) · build <12-char commit sha> · <yyyy-MM-ddTHH:mmZ>
```

`BUILD_GIT_SHA` / `BUILD_STAMP_UTC` come from `android/app/build.gradle.kts` (`-PBUILD_GIT_SHA=…`
overrides; a tree with no `git` gets `unknown` and does not fail).

## 2. Install it

The APK is copied outside the repo so it is not a 60 MB blob in `main`'s history:

```
~/linkup-dist/linkup-debug-3ed0474ba06a.apk   # 59,719,923 B
~/linkup-dist/SHA256SUMS.txt                  # 45a877c88a9c7f9efb8f9390fd873a42550627b08345bfe3ccaa9bd35d420175
adb install -r ~/linkup-dist/linkup-debug-3ed0474ba06a.apk
```

That stamp (`BUILD_GIT_SHA = 3ed0474ba06a`) is the commit whose sources produced this exact APK, i.e.
the parent of the commit that only adds this page. Rebuild from a later commit and the stamp follows.

`-r` replaces the app and keeps its data (identity, paired friends, imported organizer keys, the
"announcements online" preference). `adb uninstall org.linkup.app` first only if you want a clean
install — that deletes the identity, which changes your `user_id`.

Confirm in-app: **Settings (tab 3) → Build** shows the same `build <sha>` that is in the file name and
in `SHA256SUMS.txt`.

## 3. Announcements: the chain, and the one thing that was actually broken

The receive chain as it exists in `android/` after this branch:

```
LinkUpBleService.scheduleDeviceSync()          ← the pass, foreground + online + consent
  ├─ sync.enrollIfNeeded()                     ← POST /device/v1/enroll (bearer = install pubkey)
  ├─ refreshOrgKeysOnce()                      ← GET /org/v1/keys → OrgKeyStore.trustFetched()
  │                                             (fetched table OWNS its key_id: fetched > bundled)
  └─ pullAnnouncementsOnce(sync)               ← GET /device/v1/announcements?since=0
        sync.pullAnnouncementFrames(0)         ← ReportSyncCoordinator → DeviceApiClient
        for each row: handleIncomingFrame("http-announcements", frame_hex)
              RelayEngine.onReceiveRaw(locallyFetched = true)
                decode → expiry/skew → dedup(msg_id) → verifyBroadcast (org key table)
                  ├─ verified  → onBroadcastDelivered → deliveredBroadcasts → Announcements page
                  └─ unknown_key → PendingAnnouncementWaitlist (HELD, invisible; cap 32, age 300 s)
                                     re-verified when a key for that key_id arrives
```

### What was broken

**The poll never ran on a default install.** `GET /device/v1/announcements` was gated on
`ReportSyncSettings` — "Share my reports with organizers" — which is **OFF by default**. Announcing is
receiving; sharing is uploading. iOS has drawn that line from the start (`AnnouncementsSyncSettings`,
"ON unless the user turned the organizer announcements fetch off"). So on a fresh Android install the
screen could only ever say "no announcements", and no error anywhere said why.

Fixed in three parts:

1. `AnnouncementsSyncSettings` + `UplinkOptIn.KEY_ANNOUNCEMENTS_FETCH` — a separate consent,
   **ON by default**, gated on the build having an organizer host (same shape as iOS).
2. `LinkUpBleService.scheduleDeviceSync()` (was `scheduleReportSync`) runs if *either* consent is on;
   announcements and reports are gated separately inside the pass, and the org-key refresh is shared
   and still runs **before** the rows that need it.
3. New **Settings → Announcements → "Organizer announcements online"** switch, so the choice is
   visible and reversible instead of implied.

Also fixed: **resume is now a pull trigger.** The 2 s tick that used to drive everything only runs
while the BLE transport is up, so a phone with Bluetooth off never polled. `setAppForeground(true)`
now forces one pass — an organizer announcement no longer requires Bluetooth to be on.

### Proven, not assumed

- `AnnouncementsSyncSettingsTest` — a fresh install fetches announcements while sharing no reports;
  the two switches are independent (Robolectric, so the prefs default is real, not asserted from a
  string).
- `AnnouncementsSyncWiringTest` — reads `LinkUpBleService.kt` and pins the call sites: the pass
  consults the announcements switch, the feed pull sits inside the announcements branch, the key
  round stays ahead of the rows, resume forces a pass, and every row goes through
  `handleIncomingFrame` (never the unsigned row text).
- `AnnouncementsHttpReceiveTest` — real signed frames through `DeviceApiClient` →
  `ReportSyncCoordinator` → `RelayEngine`: a fetched row verifies with the **fetched** key and shows
  the frame's text (not the row's); a row for a key this phone lacks is **held**, then delivered
  exactly once when the key arrives; a junk row is skipped, not fatal.
- `LiveDeskKeysFeedTest` — the **verbatim** live `GET /org/v1/keys` body (584 B, sha256
  `d8b552b0…`): the desk spells the key `pk_hex`, publishes `key_id 1`
  `fc7eba49…` / `src_id 332fdabf…`, reports `precedence: server_wins` and its own collision with the
  debug bundled demo key — and the parser accepts all of it. After that key is trusted, a
  demo-key-signed "official" alert at `key_id 1` is refused on `src_id`.

Red proof: with the old gating restored (announcements default OFF, the pass requiring the report
switch) three of those tests fail; with only the ANNOUNCE-PENDING-KEYS rule disabled, 10 of the 14
waitlist tests fail.

## 4. Honest gap list versus iOS

Works on Android today (unit-proven, plus the pieces that need no device): fetch of the desk key and
of the announcement feed, verification against the **fetched** key with fetched-over-bundled
precedence, dedupe by `msg_id` across the HTTP and BLE paths, the pending-keys waitlist (held, never
shown, re-verified on key arrival), the Announcements page + unread badge + notification, and a
resume-triggered refresh.

**Not the same as iOS yet:**

1. **No `since` cursor.** Android always sends `since=0` and re-reads the newest rows, relying on the
   `msg_id` dedup set. iOS keeps a `server_time` cursor. Costs bandwidth, not correctness.
2. **No `?zone=` audience scoping.** iOS sends the heat zones the reader is standing in; Android sends
   nothing, which the server reads as "no zone filter". So an announcement addressed to another zone
   can appear. Every such row is still signature-verified, so this is a relevance gap, not a trust gap.
3. **Announcements are not displayed while the app is closed.** There is no background fetch and no
   push; the notification is raised when a row arrives in the foreground. Same as iOS in practice
   (`appIsActive` gate), but worth saying out loud before a field test.
4. **No "waiting for a key" affordance in the UI.** A held announcement is invisible by design (iOS
   does the same — `.awaitingKey` is a gate result, not a row). The count is only in the transport log
   (`RX HELD …`, `ANNOUNCE pending=N`).
5. **A live announcement needs an enrolled device.** `GET /device/v1/announcements` answers `401`
   without a device token; the client enrolls once and retries once, so this is automatic — but an
   install that cannot reach `POST /device/v1/enroll` gets nothing. `/org/v1/keys` needs no token.
6. **The 60 s cadence is shared with the report feed.** One pull clock for both (as before this
   branch); iOS schedules them independently.

## 5. What was actually verified on a handset

`SM-A366B` (`RZCY2204JKZ`), the only device attached to this host:

```
$ adb -s RZCY2204JKZ install -r ~/linkup-dist/linkup-debug-3ed0474ba06a.apk
Performing Streamed Install
Success
$ adb -s RZCY2204JKZ shell dumpsys package org.linkup.app | grep -E "versionName|versionCode"
    versionCode=1 minSdk=26 targetSdk=35
    versionName=1.0
$ adb -s RZCY2204JKZ shell dumpsys package org.linkup.app | grep -E "INTERNET|ACCESS_NETWORK_STATE"
      android.permission.INTERNET: granted=true
      android.permission.ACCESS_NETWORK_STATE: granted=true
$ adb -s RZCY2204JKZ shell dumpsys activity services org.linkup.app | grep -E "ServiceRecord|isForeground"
  * ServiceRecord{6db9b80 u0 org.linkup.app/.ble.LinkUpBleService c:org.linkup.app}
    isForeground=true foregroundId=1001 types=0x00000010 ...
$ adb -s RZCY2204JKZ shell run-as org.linkup.app cat shared_prefs/linkup_uplink.xml
cat: shared_prefs/linkup_uplink.xml: No such file or directory
$ adb -s RZCY2204JKZ logcat -d -s LinkUpBle
I LinkUpBle: DEVICE-API ready: 0 frame(s) queued
I LinkUpBle: Service initialized: user_id=b01d2ff0621614dd (teodor)
I LinkUpBle: BLE transport start: srv=true cli=true running=true
```

Read that honestly:

- the build on the phone is the exact APK above (same install session), the service is up in the
  foreground, and `INTERNET` / `ACCESS_NETWORK_STATE` are granted — the HTTP path can open a socket;
- `linkup_uplink.xml` does not exist yet, i.e. **no switch has ever been touched**, which is the
  state `AnnouncementsSyncSettingsTest` asserts means "fetch announcements: yes";
- **the live feed was not exercised on this handset.** The device is in airplane mode with Wi-Fi off
  (`settings get global airplane_mode_on` → `1`, `wifi_on` → `0`, `dumpsys connectivity` →
  `Active default network: none`), which is the right state for a BLE-only field test and not
  something this lane changed. `scheduleDeviceSync` bails at `isNetworkOnline()` by design, so no
  `ORG-KEYS` / `DEVICE-API announcements` line appears. Turn networking on and the next resume
  (`setAppForeground(true)`) forces the first pass immediately.
- the phone was locked, so the Settings screen could not be screenshotted; the stamp was read from
  `dumpsys` / `BuildConfig` of that same build instead.

To prove the feed itself end to end you need either an enrolled install on a networked phone, or the
local server: `/device/v1/announcements` answers `401` without a device token (the client enrolls once
and retries once), while `GET /org/v1/keys` is unauthenticated.
