# Release terminology and debug-only inventory (task 30f6662a)

Step 1 of the release-UX task: one shared word list for iOS and Android, written **before** any UI
change, so both apps use the same attendee language. Implementation follows after REDESIGN-2 and the
Android integration batch merge (same UI files).

## 0. Product name

The product is **LinkUp**; that is the only spelling allowed in display copy, titles, docs prose and
accessibility labels. Everything else follows the wire/API contract and does not change.

| Context | Canonical form | Examples |
|---|---|---|
| Display copy, screen titles, docs prose, `aria-label`, notification text | `LinkUp` | "Welcome to LinkUp", "My LinkUp code", `<title>LinkUp · Organizer desk</title>` |
| Package, bundle id, URI scheme, domain-separation string, file name, CI artifact | lowercase `linkup` | `org.linkup.app`, `linkup://pair`, `linkup-heat-up-v1`, `res/xml/linkup_widget_info.xml`, `linkup-debug-apk` |
| Protocol identifier, constant, env var | UPPERCASE `LINKUP` | `SERVICE_LINKUP`, `LINKUP_BIT`, `LINKUP_MSG_V1`, `LINKUP_SCREENSHOT_DIR` |
| All-caps screen titles (design language, see `docs/ui-ref/`) | caps in the string, or caps in CSS | iOS "SCAN LINKUP CODE"; organizer-web keeps the caps look with `text-transform` |

Never `Linkup`. The CI `fixtures` job runs a naming guard (`.github/workflows/ci.yml`) that fails on
that one mixed-case variant.

Rules:
1. Release builds say what the person experiences, not how it works. No protocol names, key types,
   hex IDs, radio units or algorithm names on release screens.
2. Every string below is changed identically on iOS and Android (English UI; keep copy short).
3. Developer tools move to a **Developer** area compiled only into debug builds
   (iOS `#if DEBUG`; Android `src/debug/` source set or `if (BuildConfig.DEBUG)` around the
   entry point **and** the screen code, so release has no route to it).

## 1. Terminology changes (release-facing)

| Current (where) | Release wording | Notes |
|---|---|---|
| "Nearby Peers (N)" (radar list) | "Friends nearby (N)" / "Phones nearby (N)" | Friends vs. other LinkUp phones are listed separately; never "peer". |
| "-67 dBm" (radar rows, both) | "Very close" / "Nearby" / "Far" / "Not nearby" (+ "About 1 m" inside Very close only) | CAL-2 (63ec22e0): RSSI bands on the filtered signal, Very close ≥ −62 dBm, Nearby ≥ −78 dBm, 3 dB hysteresis, Not nearby after 30 s without an advert. Meters are shown only inside Very close (rounded to 0.5 m), because beyond that they are off by ×2 or more. No 4th "Close" word. Raw dBm → Developer only. |
| "Direct BLE · a1b2c3d4" (chat header) | "Connected directly" | Hex short id → Developer only. |
| "✈ Airplane-Mode BLE Active" (header chip) | "Works offline · Bluetooth on" | Keep the airplane glyph; "BLE" → "Bluetooth". |
| "⚠ BLE Paused · Tap to Start" | "⚠ Bluetooth paused · Tap to turn on" | |
| "◷ Queued for BLE relay (max 2 hops)" (outgoing bubble) | "Sending…" | Replaced by the MSG-STATUS states (489508d2): Sending… / Sent / Delivered / Not delivered. |
| "Hop Trace & delivery receipt enabled" | "You'll see when your message is delivered" | |
| "✓ Delivered · A→B→C" | "✓ Delivered" (+ "via 2 phones" secondary) | Hop list with ids → Developer only. |
| "Scan a friend's LinkUp QR code offline to start messaging over BLE relay." | "Scan a friend's LinkUp code to start chatting – no signal needed." | |
| "Forget this device in Settings → Bluetooth if messages stay queued." | "Messages stuck on Sending? Open Settings → Bluetooth, forget this phone, then try again." | Keep (user-actionable), plain words. |
| "✓ Ed25519 Verified" (alerts) | "✓ Official" | Signature check unchanged; only the label. |
| "Ed25519-signed organizer alerts will appear here and relay up to 2 hops." | "Official festival announcements will appear here, even without signal." | |
| "Ed25519-verified organizer alerts" | "Official announcements" | |
| "Organizer Ed25519 seed (64 hex chars)" | "Organizer key" (masked) | Organizer compose stays key-gated; field label only. |
| "Signed alert queued (Ed25519 Key #1)." | "Announcement sent." | Key number → Developer only. |
| "Signed stage update queued for X." | "Stage update sent for X." | |
| "~N HLL" / "Passive HLL: ~N" (stage cards) | "About N people around" | Algorithm name → Developer only. |
| "Nm queue" | "~N min wait" | |
| "Logs" toolbar button (Radar, both) | removed in release | Moves into Developer. |
| iOS `AppState.bleStatusText`: "BLE Active (Scan + Adv)" / "BLE Scanning" / "BLE Advertising" / "BLE Unsupported" | "Bluetooth on" / "Bluetooth on" / "Bluetooth on" / "Bluetooth unavailable on this phone" | Scan/advertise split → Developer only. |
| iOS AnnouncementsView (organizer compose): "EXPIRY (TTL)" / "0/200 bytes" / "Signed announcement queued for BLE relay (…)" / "No verified announcements yet." | "Expires" / "0/200 characters" / "Announcement sent." / "No announcements yet." | The 200-byte limit stays enforced; only the counter label changes. |
| iOS Broadcasts toolbar "Org Key" label + sheet title | "Organizer" | Same on Android. |
| "Org: X/4" + "HLL: N" (Android home-screen widget) | crowd word + "About N people around" | `LinkUpAppWidgetProvider.kt`. |
| "Waiting for signed organizer stage updates…" (iOS Broadcasts) | "Waiting for stage updates from the organizers…" | |
| "No verified broadcasts received yet." | "No announcements yet." | |
| "Verified STAGE_UPDATE" badge | "✓ Official stage update" | |
| organizer key label / "(#keyId)" and `formatOrganizerHopTrace(...)` output | "From the organizers" (no key id, no hop trace) | Key id + hop trace → Developer only. |
| Pair & Keys sheet showing the full `linkup://…` pairing URI + URI-shaped placeholder (iOS `MessagesView.swift`) | QR code + "Copy invite link" button only; raw URI text hidden; placeholder "Paste an invite link" | The link is still copied to the clipboard intact; only the on-screen text changes. |
| "Copied pairing URI to clipboard." / "Failed to import URI." / importer feedback | "Invite link copied." / "That link didn't work. Ask your friend to show their LinkUp code again." / "Added <name> as a friend." | Same on Android `QrScanActivity.kt`. |
| "…offline with up to 2 relays" (iOS empty Conversations) | "Chats work without signal – messages hop through phones nearby." | |
| iOS widget empty state "No stage broadcasts yet. Open LinkUp to receive offline BLE updates." | "No stage updates yet. Open LinkUp to get them – no signal needed." | iOS widget (`LinkUpWidget`). |
| iOS widget description "…passive Bluetooth count." + unlabeled approximate count | description "Live stages and how crowded they are."; count shown as "About N people around" | iOS and Android widgets use the same words, but each platform's widget is listed separately here. |
| "LinkUp Offline BLE Active" / "ID <hex> · 0 internet · 1-2 hop relay ready" / channel "LinkUp BLE Transport" (Android foreground-service notification) | "LinkUp is active offline" / "Bluetooth on · no signal needed" / channel "Offline connection" | `LinkUpBleService.kt`. |
| "$body · N hop(s) · 0 internet" / "Verified Ed25519 · N hop(s)" (announcement notification) | body + "Official · no signal needed" | Notifications are release-facing too. |
| "Org: Busy (3/4)" + "HyperLogLog passive Bluetooth count" footer (Stages) | "Crowd: Busy" + "Crowd level from the organizers and nearby phones." | Combined with CROWD-COLORS ad291f0f. |
| "Copy Pairing URI" / "Import Friend or Organizer URI" / "Import URI" / "Paste URI" | "Copy invite link" / "Import link" / "Import link" / "Paste link" | Both platforms (`QrScanActivity.kt`, iOS Pair & Keys). |
| "My Display Name (1–32 UTF-8 bytes)" | "My display name" | Validation message in plain words: "Choose a shorter name" (the limit is 32 bytes, so never promise a character count). |
| "ID <hex>" (Radar header), "ID: <hex>" (chat subtitle / conversation rows) | hidden in release | Developer only. |
| "64-char hex Ed25519 seed (32 bytes)" / "org_keys" errors | "Invalid organizer key." / "Organizer key not recognized." | RFC 8032 test broadcaster → debug source set. |

Intentionally kept technical (user safety): the Bluetooth permission explanation and the
Settings → Bluetooth recovery hint, because the person must find the system setting by that name.

## 2. Debug-only inventory (move to Developer, absent in release)

| Item | iOS | Android |
|---|---|---|
| Event Log / "Gate 2 Event Log (LOG-v1)" | `RadarView.swift` Logs button + sheet | `MainActivity.kt` "Logs" chip + `logsSheetView` |
| Reset Passive HLL Counter | Logs/Pair & Keys sheet | `MainActivity.kt` (~L1960) |
| Obstacle filter (peer user_id hex input) | — | `MainActivity.kt` (~L1971) |
| Raw RSSI / dBm, hex user ids, hop traces with ids | Radar rows, chat header | Radar rows, chat header |
| Demo test key helper ("Demo test Key #1") | `OrganizerComposeSheet` | organizer compose |
| Test injectors / fixture loaders / crowd-level injector | where present | where present |

Stays in release: pairing (My QR / Scan), conversations, radar, stages & announcements, username,
Bluetooth / notification / camera / location permission prompts and their Settings shortcuts,
organizer compose (key-gated).

## 3. Acceptance reminder
Proof is all three together, never the grep alone: (1) a real **release** build on each platform
(iOS Release configuration, Android `assembleRelease`) alongside the debug build; (2) a source check
that every section-2 entry point and screen sits behind `#if DEBUG` / the debug source set; (3) release
screenshots of every main screen showing none of section 2. As an extra check, a grep of the release
binary/APK strings for "HLL", "dBm", "Ed25519", "LOG-v1", "STAGE_UPDATE" finds nothing user-visible.
All distances are estimates and are always shown with "About" (never as a precise location).
