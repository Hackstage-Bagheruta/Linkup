# LinkUp — Final Idea Overview

## Core Idea (Unchanged)
**LinkUp helps festival-goers find and meet their friends when cellular networks fail.**
It is an offline-first, cross-platform **iOS & Android** companion app that runs in Airplane Mode over Bluetooth Low Energy — with zero internet, zero accounts, and no central server.

---

## 1. Proven Features (Built & Verified on `main`)
- **Offline Friend Messaging (1–2 Hop BLE Relay):** Direct and 1–2 hop store-and-forward chat between iPhone and Android with persistent deduplication, delivery status (`Sending…` → `Sent` → `Delivered`), local chat history, and conversation/friend removal.
- **BLE Proximity Radar:** Compass-stabilized nearby-friend radar using filtered Bluetooth signal strength to show who is close.
- **Offline 3D Festival Map & Meeting Points:** Bundled offline 3D map with stage/POI cards, 1-tap **"Meet here"** messages to friends, live stage crowd levels, and home-screen stage widgets.
- **Verified Organizer Alerts:** Cryptographically signed (Ed25519) safety alerts and stage updates that spread offline up to 2 hops without spoofing.
- **Offline QR Friend Pairing:** Instant local friend pairing via QR code with zero network dependency.

---

## 2. Implemented on Branches (Pending Multi-Phone Field Proof)
- **One-Scan Mutual QR Pairing (`LOW-2`):** Scan one phone's rotating `v=2` QR code and compare a 6-digit confirmation code (SAS) to add each other mutually with anti-MITM protection. *(Unit-tested on iOS & Android; awaiting physical iPhone ↔ Android demo.)*
- **Opt-In Friend Direction Arrow (`LOW-1`):** Private, direct-only encrypted GPS sharing (OFF by default, 15-minute auto-expiry, instant stop, RSSI fallback, zero coordinate logging) powering a Find-My style directional arrow outdoors. *(iOS core/UI/tests implemented; final UI wiring & Android parity remaining.)*
- **Background Message & Alert Notifications (`NOTIF-1` / `LOW-9`):** First-launch notification opt-in and local alerts for incoming messages and announcements.

---

## 3. Researched Extensions & Optional Future Possibilities
*These are optional enhancements to the same core friend-finding mission — not a change to the product:*
- **Optional UWB & IMU Refinement:** Researched in `docs/research/uwb-apple-cross-platform.md` and `docs/research/uwb-android.md`. Direct iPhone ↔ Android phone-to-phone UWB is not supported by Apple Nearby Interaction, so UWB is only viable as an optional iPhone-to-iPhone precision tier or via dedicated dual-stack UWB hardware beacons. Phone IMU fusion (gyroscope/accelerometer/compass) can smooth arrow rotation between fixes, but cannot provide standalone peer range or position.
- **Ultrasound / Acoustic Fusion (Research Concept):** Explored as a theoretical short-range refinement; not implemented due to high festival noise floor and crowd attenuation.
- **Release UX & Attendee Terminology:** Final pass replacing remaining developer terms with plain attendee language and restricting diagnostic logs to debug builds.

---

## 4. Separate Integrations / Out of Scope
The following are **not** part of LinkUp's core product and are noted only as separate future integrations or out-of-scope concepts:
- Festival-wide crowd-flow analytics
- Organizer / ticketing AI assistants
- Camera / video-based tracking
- Dedicated minor-safety wearables
