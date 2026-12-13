# Android announcement proof on hardware — NOT deck assets

Captured 2026-12-13 from `SM-A366B` (`RZCY2204JKZ`) running the debug APK
`linkup-debug-3ed0474ba06a.apk` (`BUILD_GIT_SHA 3ed0474ba06a`, sha256
`45a877c8…`, 59,719,923 B) at the device's natural resolution, `adb exec-out screencap -p`, no
scaling.

These are **verification evidence for the one-line confirmation asked for, not pitch-deck material.**
The deck uses the iOS screenshots. Do not move these into `docs/pitch/`.

| File | What it shows |
|---|---|
| `01-compass-tab-no-friends-nearby.png` | Compass tab, 1080×2340 — no peers in range, "Friends nearby (0)" |
| `02-alerts-tab-announcements-entry.png` | Alerts tab — the "Announcements · Official updates · no signal needed" entry |
| `03-announcements-page-empty-no-rows.png` | Announcements page — the state the live feed is in right now: **"No announcements yet."** |
| `04-settings-announcements-on-build-stamp.png` | Settings — **"Organizer announcements online" ON** while **"Share my reports with organizers" OFF**, and the Build line `Version 1.0 (1) · build 3ed0474ba06a · 2026-12-13T06:06:42Z` |

## What was observed, in the app's own words

With the radio on (cellular LTE, validated) and a cold start at 08:27 local, the first resume ran the
sync pass. `logcat -s LinkUpBle`:

```
I LinkUpBle: DEVICE-API ready: 0 frame(s) queued
I LinkUpBle: ORG-KEYS served=1 skipped=0 trusted=1 added=[1] replaced=[] ttl=1800s server_precedence=server_wins
```

So the desk's key was pulled live from `https://linkup.zuik.us.to/org/v1/keys` and installed into the
fetched slot. The announcement GET that follows it on the same pass succeeded and returned **zero
rows** — `pullAnnouncementsOnce` logs `DEVICE-API announcements unavailable this pass` on a failure and
`rows=N new=M` on a non-empty answer, and neither line appeared — hence the empty page in
`03-announcements-page-empty-no-rows.png` rather than a hidden or refused row.

`shared_prefs/linkup_uplink.xml` does not exist on the device (no switch was ever touched), and
`isAnnouncementsFetchEnabled` defaults to `true` while `isReportSyncEnabled` defaults to `false` — which
is why the Settings screenshot can show announcements ON and report sharing OFF at the same time.

## Personal data

None in the four images above: no friend names, no `user_id`, no message text, no conversations. The
Compass, Alerts and Announcements screens were in their empty states, and Settings shows only switches,
wording and the build stamp. One exploratory capture that landed on the system dialer (contacts and a
phone number) was deleted on the spot and is not in this repository or in the branch.
