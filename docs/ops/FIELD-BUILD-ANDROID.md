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
| `:app:assembleDebug` | `app-debug.apk`, 59,592,439 bytes |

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
~/linkup-dist/linkup-debug-<sha12>.apk      # beside SHA256SUMS.txt
adb install -r ~/linkup-dist/linkup-debug-<sha12>.apk
```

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
