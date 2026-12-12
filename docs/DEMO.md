# LinkUp — 3-Minute Airplane-Mode Stage Demo Script & RF Fallback Playbook

- **Task:** `b1a84640` (`docs/DEMO.md`)
- **Owner:** `ania-gemini` (Gemini #4 — QA/Interop & Demo Choreography Lead)
- **Grounding:** `BLE-SPEC v1.2` (`docs/SPEC.md`), `docs/TEST_MATRIX.md`, `fixtures/widget-seed.json`, `core/signal/README.md`
- **Hard Cap:** `<= 3:00` (`180 s`) · **Target Runtime:** **`2:55` (`175 s`)** (`5 s` hard buffer before buzzer; `5–10 s` recoverable slack built into beat transitions)
- **Topology:** 3 physical phones (**A = Android Sender**, **B = Android/iOS Unpaired Relay**, **C = iOS Receiver**) in **strict Airplane Mode** (Cellular OFF, Wi-Fi OFF, Mobile Data OFF, **Bluetooth ON only**), demonstrating all **5 LinkUp v1 features (`F1`–`F5`)** live with zero cloud, zero mesh bloat (`max_hops = 2`), and zero ML.

---

## 1. Hardware Roster & Physical Stage Layout

### 1.1 Device Roster

| Slot | Role on Stage | Recommended Hardware | Pairing State at `0:00` | On-Screen View |
|---|---|---|---|---|
| **Phone A** | Sender + Organizer Console | **Android** (API 31+, e.g. Pixel / Samsung) | Unpaired with C (paired live at `0:20`; backup pre-paired toggle ready); **never** paired with B | QR Pair → Chat Compose → Organizer Broadcast (`key_id = 1`) + Forged-Packet trigger |
| **Phone B** | **Unpaired** Walking Relay | **Android or iOS** (mixed OS; Android preferred for live relay queue HUD) | **Intentionally UNPAIRED** with both A and C | Relay Queue / Hop Inspector (`hop_count 0 → 1`, `sent_to`, `RECEIPT` pruning) |
| **Phone C** | Receiver + Projector Phone | **iOS** (iPhone, wired HDMI/USB-C capture or overhead doc-cam so Wi-Fi stays OFF) | Unpaired with A (paired live at `0:20`); **never** paired with B | QR Scanner → Chat + **Hop Trace** → Friend Radar (Kalman + Compass) → Signed Alert + **Passive HLL** + **Attendee Widget** |
| **Spare D** | Hot Spare (backstage/pocket) | **Android or iOS** (pre-loaded identical build, `org_keys.json`, `widget-seed.json`) | Pre-paired backup profile for A/C | Standby in Airplane Mode + BT ON, screen awake |
| **BLE Props** | Non-LinkUp Crowd Devices | 2–3 personal BLE devices (smartwatch, open earbuds case, laptop BT) — **no LinkUp installed** | N/A | Kept within `1 m` of Phone C table to guarantee live non-LinkUp BLE advertisements for `F3` |

> **Display Rule:** Mirror **Phone C** via **wired USB-C/Lightning-to-HDMI** (or a physical overhead camera). Do **not** use wireless AirPlay/Chromecast — Wi-Fi must remain strictly **OFF** in Airplane Mode.

### 1.2 Physical Stage Placement & RF Isolation (for 1-Hop Relay `F1`)

To prove **genuine 1-hop store-and-forward (`A → B → C`)** rather than accidental direct `A → C` delivery:

```
  [Stage Left: Phone A]   ~~~~~~  > 15–25 m OR Faraday Pouch  ~~~~~~   [Stage Right: Phone C + Camera/HDMI]
       (Android)                                                                     (iOS)
           │                                                                           ▲
           └── 1. Phone B walks to A (< 1 m), ingests MSG (hop 0 → 1) ────────────────┘
               2. Phone A drops into Faraday pouch (or stays > 20 m away)
               3. Phone B walks to C (< 1 m), delivers MSG (C shows "Alex → <B> → me")
```

- **Preferred Venue Method (Large Stage / Hallway):** Position **Phone A** at Stage Left and **Phone C** at Stage Right (`>= 15–25 m` apart, or behind the presenter's body/podium).
- **Compact Stage Method (Small Room `< 12 m`):** Immediately after Phone B ingests A's `MSG` at `0:55`, Phone A Handler places Phone A inside a **Faraday RF-shield pouch** (verified at T-10 min to drop RSSI below disconnect threshold) until `1:18`, then removes A for the Radar & Organizer beats. Never rely on hoping BLE won't cross a 4 m table.

---

## 2. Pre-Stage Setup Checklist (`T-15 min` to `T-1 min`)

Complete every box in order before stepping on stage (`TEST_MATRIX.md` §2):

| Window | Action | Verification / Pass Bar |
|---|---|---|
| **T-15 min** | **Pre-Airplane-Mode Clock Sync** (while still online) | Enable Automatic Network Time on A, B, C, and Spare D. Compare wall-clock seconds side-by-side: delta **`< 5 s`** across all phones (>59× safety margin inside `±300 s` protocol skew window, `SPEC.md` §6.1, §11.3). |
| **T-13 min** | **Strict Airplane Mode + BT ON** | Enable **Airplane Mode** on A, B, C, Spare D (Cellular OFF, Wi-Fi OFF, Mobile Data OFF). Turn **Bluetooth ON** only. Disable AirDrop, Nearby Share, and Personal Hotspot to reduce 2.4 GHz clutter. |
| **T-11 min** | **First-Launch Username, Permissions & Foreground Screen-Awake** | Complete `LOW-8` username onboarding (`Alex` on A, `Relay-B` on B, `Mia` on C). Verify Android `BLUETOOTH_SCAN`, `BLUETOOTH_ADVERTISE`, `BLUETOOTH_CONNECT`, Location, Camera, `POST_NOTIFICATIONS`; iOS Bluetooth, Camera, and Notifications (open **Stages → Announcements** once at T-11 min to grant notification alerts cleanly before going on stage). Set **Auto-Lock = Never** (or max 30 min) and Brightness = `85–100%` on all phones. **All apps stay in foreground** (v1 discovery is foreground-only; iOS background moves UUID to Apple overflow area, `SPEC.md` §3.1). |
| **T-9 min** | **Identity, Organizer Key & Widget Seed Audit** | Confirm unique 8-byte `user_id` per phone (never `00..00` or `ff..ff`), clean display names (`Alex` on A, `Relay-B` on B, `Mia` on C), bundled `fixtures/widget-seed.json` (`Main Stage` / `Signal Coast` / `12 min` / `crowd 3`; `Garden Stage` / `Night Bloom` / `3 min` / `crowd 1`), and preloaded `org_keys.json` with test **`key_id = 1`**:<br>• `pk`: `d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a`<br>• `org_src_id` (`SHA-256(pk)[0..8]`): `21fe31dfa154a261` |
| **T-7 min** | **Clean State + Android GATT 133 Smoke Check** | Run a 1-message smoke write `A (Android) ↔ C (iOS)` to confirm `LINKUP` service discovery (`6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00`), MTU negotiation (`W = min(mtu - 3, 512)` on Android `TRANSPORT_LE`; `.withoutResponse` sizing on iOS, `SPEC.md` §3.3), and zero `GATT_ERROR (133)`. If 133 occurs: wait 10 s cooldown, or toggle **BT OFF → 5 s → BT ON** once and re-verify. |
| **T-4 min** | **Reset Demo Queues & Calibrate Compass** | Clear dedup sets, outbound relay queues, and chat history on A, B, C. Reset A↔C pairing (keep backup pre-paired toggle armed). Confirm B is **unpaired** with both A and C. Perform a 2-second figure-8 magnetometer calibration on Phone C away from stage speakers. |
| **T-2 min** | **Camera / HDMI Framing & Battery Check** | Verify Phone C screen is sharp on the projector (status bar Airplane + BT icons clearly legible). Battery `>= 60%` on all phones; Do Not Disturb ON; mute notification chimes that might steal focus. |
| **T-1 min** | **Take Positions & Final Check** | Open LinkUp foreground home screen on A, B, C. Confirm non-LinkUp BLE props (watch/earbuds) are awake near C. Start stopwatch on first spoken word. |

---

## 3. Presenter Role Assignment

### Standard 4-Person Stage Team

| Role | Person / Station | Responsibilities |
|---|---|---|
| **Speaker / Timekeeper** | Center stage (mic + visible stopwatch) | Delivers concise narration, enforces hard beat timestamps (`0:20`, `0:45`, `1:30`, `1:55`, `2:20`, `2:45`, `2:55`), calls `<= 5 s` fallbacks seamlessly if any radio lags, handles judge Q&A. |
| **Phone A Handler** | Stage Left | Holds Android Phone A (`Alex`), displays QR code at `0:20`, sends `MSG` at `0:48`, shields/isolates A during 1-hop handoff, triggers Organizer signed `STAGE_UPDATE` / `ALERT` (`key_id = 1`) and forged-packet demo at `1:55–2:15`. |
| **Phone B Walker** | Mobile (Stage Left ↔ Stage Right) | Holds **unpaired** Phone B (`Relay-B`). Stands by A at `0:45` to ingest `MSG` (`hop 0 → 1`), visibly walks across stage to C at `1:00` to deliver 1-hop `MSG` (and carries `RECEIPT` back toward A at `1:20`), relays Organizer broadcast at `2:00`. |
| **Phone C & Camera Handler** | Stage Right (at HDMI / doc-cam) | Holds iOS Phone C (`Mia`) steady under camera/HDMI. Scans A's QR at `0:25`, highlights **Hop Trace** (`Alex → Relay-B → me`) at `1:10`, rotates Phone C for Kalman + `±22.5°` Compass Radar at `1:30`, highlights verified signed broadcast + dropped forgery at `2:05`, zooms into **Passive HLL + Attendee Widget** at `2:20`. |

> **Compact 2–3 Person Mapping:** If presenting with 3 people, Speaker also operates Phone A; if 2 people, Presenter 1 covers Speaker + Phone A + walks Phone B, while Presenter 2 operates Phone C + camera zoom.

---

## 4. Second-by-Second Timed Choreography (`0:00` – `2:55`)

### 4.1 Quick-Glance Time Budget

| Time | Duration | Beat | Features | Hard Cut-Off Cue |
|---|---|---|---|---|
| `0:00–0:20` | `20 s` | Hook & Airplane-Mode Proof | Setup | At `0:20`, phones already moving to QR scan |
| `0:20–0:45` | `25 s` | Offline QR Pairing + Unpaired Relay Proof | **F2** | At `0:45`, A & C paired; B shown unpaired |
| `0:45–1:30` | `45 s` | 1-Hop Store-and-Forward `A → B → C` + Hop Trace + `RECEIPT` | **F1** | At `1:30`, switch C directly to Friend Radar |
| `1:30–1:55` | `25 s` | Friend Discovery Radar (Kalman RSSI + `±22.5°` Compass Gate) | **F2** | At `1:55`, switch to Organizer Broadcast |
| `1:55–2:20` | `25 s` | Signed Organizer Broadcast (`Ed25519`) + Forgery Drop | **F4** | At `2:20`, open HLL + Attendee Widget |
| `2:20–2:45` | `25 s` | Passive Crowd Sensing (`HyperLogLog`) + Attendee Widget | **F3 + F5** | At `2:45`, stop tapping, deliver close |
| `2:45–2:55` | `10 s` | Architecture Recap & Hard Stop (`5 s` buffer to `3:00`) | All | **`2:55` DONE** (`5 s` margin to `3:00`) |

---

### 4.2 Detailed Beat-by-Beat Script

#### Beat 1 — `0:00–0:20` (`20 s`): Hook & Strict Airplane-Mode Proof
- **Actions:**
  - `0:00`: Handlers hold up **Phone A (Android)**, **Phone B (Relay)**, and **Phone C (iOS on projector)** showing the OS status bar / Quick Settings.
  - `0:08`: Phone C Handler briefly pulls down Control Center (2 s) so judges clearly see **Airplane Mode ON, Cellular OFF, Wi-Fi OFF, Bluetooth ON**, then returns to LinkUp foreground.
- **Speaker Script:**
  > "At a 140,000-person festival, cell towers saturate in minutes and Wi-Fi doesn't exist. You lose your friends, miss stage changes, and organizers can't reach the crowd. Every phone on this stage — Android and iOS — is in **strict Airplane Mode**: cellular off, Wi-Fi off, Bluetooth only. Zero cloud, zero internet. This is LinkUp."
- **On-Screen Proof:** Airplane icon + BT active on all 3 phones; LinkUp foreground UI running cleanly with zero network-error banners.
- **Spec Ref:** `SPEC.md` §3.1, `TEST_MATRIX.md` §2.

#### Beat 2 — `0:20–0:45` (`25 s`): Offline QR Pairing (`F2`) & Unpaired Relay Proof
- **Actions:**
  - `0:20`: Phone A displays its `linkup://pair?v=1&id=<16-hex>&n=Alex` QR code (`SPEC.md` §8.1).
  - `0:24`: Phone C scans Phone A's QR (and A scans C, or mutual pair completes). `"Alex"` appears immediately in C's **Conversations** tab (`Recent Conversations`).
  - `0:35`: Phone B Handler steps forward holding **Phone B**; Phone C Handler shows the **Conversations** tab to prove Phone B is **not** paired and **not** listed as a friend.
- **Speaker Script:**
  > "First, instant offline friend pairing. Alex on Android and Mia on iOS scan a signed-free local URI — `linkup://pair` — exchanging their 8-byte IDs with zero servers. Notice Phone B in the middle: **intentionally unpaired** — it's a complete stranger in the crowd and doesn't appear in either friend list."
- **On-Screen Proof:** Paired friend `"Alex"` visible on C; Phone B absent from friend list / MSG recipient picker (`F2-01`, `F2-06`).
- **Spec Ref:** `SPEC.md` §8.1, `TEST_MATRIX.md` `F2-01`, `F2-06`.

#### Beat 3 — `0:45–1:30` (`45 s`): 1-Hop Store-and-Forward Relay `A → B → C` + Visible Hop Trace + `RECEIPT` (`F1`)
- **Actions:**
  - `0:45`: Phone A Handler stands at Stage Left (out of C's range / ready with Faraday pouch). Phone B stands `< 1 m` from A.
  - `0:48`: Phone A opens **Conversations → Mia** and sends `MSG`: `"Meet at Main Stage!"` (`flags = NEEDS_RECEIPT`, `max_hops = 2`). Bubble shows **`Sending…`**.
  - `0:54`: Phone B receives the frame over `LINKUP` GATT `INBOX`, increments `hop_count` `0 → 1`, inserts its 8-byte `user_id` at offset 38 (`+8 B`), and queues it for forwarding; Phone A's bubble transitions **`Sending… → Sent`** on last-chunk hand-off (`MSG-STATUS`). Phone A goes into Faraday pouch (or stays isolated at Stage Left).
  - `1:00`: Phone B Handler **physically walks** across stage to Phone C (`< 1 m`).
  - `1:08`: Phone C receives `"Meet at Main Stage!"` within `<= 10 s`, displays the visible **Hop Trace** (`Alex → Relay-B → me` or `Alex → <4B hex> → me`), and automatically emits a `RECEIPT` (`type = 0x02`, new random `msg_id`, 8-byte payload = original `msg_id`).
  - `1:20`: Phone B walks 2 steps back (or returns to A) so `RECEIPT` prunes the relay queue and transitions A's outgoing bubble to **`✓ Delivered`**.
- **Speaker Script:**
  > "Now Alex and Mia are separated across the venue. Alex sends *'Meet at Main Stage!'* on Android. Unpaired stranger Phone B passes by, picks up the packet automatically — incrementing `hop_count` from 0 to 1 and stamping its ID in the 8-byte Hop Trace — then walks across the festival to Mia's iPhone. Boom: Mia receives the message in Airplane Mode, sees the exact path **Alex → Relay-B → me**, and her iPhone auto-emits an 8-byte delivery `RECEIPT` that prunes the relay queues. Hard-capped at **2 relays max** — so we never suffer mesh broadcast storms."
- **On-Screen Proof:**
  - Phone A: live `MSG-STATUS` progression **`Sending… → Sent → Delivered`** (`489508d2`).
  - Phone B: `hop_count = 1`, frame queued → then pruned on `RECEIPT`.
  - Phone C: exact UTF-8 message + visible Hop Trace `Alex → Relay-B → me`.
- **Spec Ref:** `SPEC.md` §3.3, §4, §5.3, §6.1–§6.3, §9.1–§9.3, §9.7; `TEST_MATRIX.md` `F1-02`, `F1-04`, `F1-05`, `F1-06`.

#### Beat 4 — `1:30–1:55` (`25 s`): Friend Discovery Radar — Kalman RSSI + Compass Bearing Gate (`F2`)
- **Actions:**
  - `1:30`: Phone A leaves Faraday pouch (stands `~3–5 m` away from C). Phone C opens **Friend Radar**.
  - `1:34`: Phone A Handler steps closer (`5 m → 1.5 m`) and briefly steps behind their torso to mimic festival body-blocking; Phone C shows smooth distance estimate (`NEAR → IMMEDIATE`) without erratic jumping.
  - `1:43`: Phone C Handler smoothly rotates Phone C **`180°` away** from Phone A (compass gate disengages outside `22.5° + 3.0° = 25.5°`), then rotates back to face Phone A (locks smoothly inside the **`±22.5°` / `45°` forward cone**).
- **Speaker Script:**
  > "Messages tell you *where* to meet; the Friend Radar gets you the last 30 meters. Raw BLE RSSI jumps wildly in crowds, so we run a deterministic 1D Kalman filter — `Q = 0.125`, `R = 4.0` — cutting variance by over 70% so body-blocking doesn't cause distance flicker. Rotate the phone away and our `±22.5°` compass gate — with `3°` hysteresis across North — suppresses false hits; point back at Alex and it locks right on."
- **On-Screen Proof:** Live distance readout (`m` + `IMMEDIATE`/`NEAR` badge) moving smoothly + directional cone highlight turning OFF at `180°` and ON when pointed at A.
- **Spec Ref:** `core/signal/README.md` §1–§2 (`kalman.mjs`, `compass.mjs`); `TEST_MATRIX.md` `F2-04`, `F2-05`.

#### Beat 5 — `1:55–2:20` (`25 s`): Signed Organizer Broadcast (`F4`) + Forgery Drop Security Demo
- **Actions:**
  - `1:55`: Phone A Handler opens **Stages → Announcements → Organizer Compose** (key-gated via masked Ed25519 signing seed matched against preloaded `org_keys.json` `key_id = 1`, `org_src_id = 21fe31dfa154a261`).
  - `1:58`: **Security proof first (or side-by-side):** Phone A triggers a forged broadcast (same `msg_id`, 1 flipped byte / invalid Ed25519 signature). Phone C drops it cleanly (`DROP: bad_signature`) — **zero notification, unread badge stays `0`, not relayed, dedup NOT poisoned**.
  - `2:05`: Phone A taps **"Sign & Broadcast Alert"** — authentic Ed25519-signed `ALERT` (`"Main stage delayed 15 min"`, `kind = 0x01`) or `STAGE_UPDATE` JSON (`kind = 0x02`, e.g., `Main Stage` queue `12 → 20 min`, `crowd: 4`). Frame propagates via Phone B (`hop_count 0 → 1`) to Phone C.
  - `2:12`: Phone C verifies `src_id == SHA-256(pk)[0..8]` and Ed25519 signature (zeroing `hop_count` and excluding Hop Trace from signed bytes), fires an **offline local alert notification**, increments the neon **`1 NEW`** badge on **Stages → Announcements**, and opens the dedicated **Announcements** screen showing the verified alert (marking it read on open).
- **Speaker Script:**
  > "What stops a prankster from faking an evacuation alert? Only organizer broadcasts are **Ed25519-signed** against preloaded `org_keys.json`. First we inject a forged alert with a single flipped byte — Mia's iPhone drops it instantly, never displays it, never relays it, and critically **never adds its ID to the dedup set**, preventing dedup poisoning. Now the authentic signed organizer broadcast propagates through Phone B — preserving the exact 64-byte signature across hops — and verifies on Mia's phone in milliseconds."
- **On-Screen Proof:** Forged packet cleanly dropped (`NEG-07`, `NEG-16`) followed by verified Organizer Alert / Stage Update banner on C (`F4-01`, `F4-03`).
- **Spec Ref:** `SPEC.md` §7.1–§7.2, §9.4–§9.5, §10 #7/#16; `TEST_MATRIX.md` `F4-01`, `F4-03`, `NEG-07`, `NEG-16`.

#### Beat 6 — `2:20–2:45` (`25 s`): Passive Crowd Sensing (`F3` HyperLogLog) + Attendee Widget (`F5`)
- **Actions:**
  - `2:20`: Phone C Handler switches to the **Attendee Widget / Festival Dashboard** screen.
  - `2:24`: Point to the **Attendee Widget** cards seeded completely offline from `fixtures/widget-seed.json` (`Main Stage` — *Signal Coast*, `Garden Stage` — *Night Bloom*, queue times, organizer crowd level), showing the live update just received from the signed `STAGE_UPDATE` in Beat 5.
  - `2:32`: Point to the **Passive Local Crowd Counter** sitting right beside the organizer crowd badge — actively incrementing/holding steady by passively observing **non-LinkUp** BLE advertisements (smartwatches, earbuds, audience phones) with zero LinkUp app required on those devices.
- **Speaker Script:**
  > "Finally, crowd intelligence and the attendee widget — completely offline. Our **HyperLogLog** estimator passively hashes every nearby BLE advertisement — watches, earbuds, audience phones *without* LinkUp installed — into a fixed **2,048-byte** register table: under 5% error at 10,000+ devices, O(1) memory, zero ML. Right beside it, the Attendee Widget boots from bundled `widget-seed.json` and updates live from signed organizer `STAGE_UPDATE` frames — showing stage acts, queue times, and both organizer and live local crowd density side by side."
- **On-Screen Proof:**
  - Non-zero live HLL count (`2 KB` sketch) visible alongside organizer `crowd` level (`0..4`, never overwritten by local HLL, `F3-05`).
  - `Main Stage` (*Signal Coast*) & `Garden Stage` (*Night Bloom*) cards rendered with live updated `queue_min` / `crowd` (`F5-01`, `F5-02`).
- **Spec Ref:** `fixtures/widget-seed.json`, `core/signal/README.md` §3 (`hll.mjs`, `p = 11`, `m = 2048 B`), `SPEC.md` §5.4; `TEST_MATRIX.md` `F3-01..F3-05`, `F5-01..F5-04`.

#### Beat 7 — `2:45–2:55` (`10 s`): Close & Architecture Recap
- **Actions:**
  - `2:45`: Stop touching screens; leave Phone C on the live Dashboard showing Airplane Mode icon + verified alert + HLL crowd count + Attendee Widget.
  - `2:55`: **Hard stop** (`5 s` safety margin before `3:00` buzzer).
- **Speaker Script:**
  > "Three phones, Android and iOS, bit-exact `BLE-SPEC v1.2`, strict Airplane Mode from start to finish: 1–2 hop store-and-forward with visible Hop Trace, Kalman + compass friend radar, Ed25519 organizer broadcasts, 2-kilobyte HyperLogLog crowd sensing, and an offline attendee widget. Zero cloud, zero mesh bloat, zero ML. Thank you!"

---

## 5. Venue RF-Interference & Failure Fallback Playbook (`<= 5 s` Decision Rules)

Every fallback trigger has a **hard 5-second rule**: if the live step has not completed after `5 s`, execute the fallback immediately — never stall silently on stage.

| Failure Mode | Detection Trigger (`<= 5 s`) | Instant Recovery Action | Speaker Cover Line |
|---|---|---|---|
| **1. Slow BLE Scan / Crowded 2.4 GHz Venue** | `MSG` or `BCAST` not received within `5 s` of B approaching C | 1. Move phones **`< 0.5 m`** apart (antenna-to-antenna).<br>2. Do **NOT** panic-toggle Bluetooth on a single slow write; only toggle **BT OFF → 5 s → BT ON** if Android logs repeat `GATT_ERROR (133)` twice (`TEST_MATRIX.md` §2).<br>3. If B→C still stalls at `+5 s`, pull Phone A out of shield for direct `A → C` delivery + tap **Pre-Staged Hop-1 Fixture View** (`SPEC.md` §9.2 `50 B` frame) to display the verified Hop Trace. | *"We're sharing 2.4 GHz with every phone in this auditorium — bringing the relay within half a meter cuts through venue noise immediately."* |
| **2. QR Scan Glare / Stage Lighting / Focus Failure** | Camera fails to decode QR within `3 s` | 1. Tilt Phone A `30°` off overhead spotlight once (`2 s`).<br>2. At `5 s`, tap **Backup Pre-Paired Profile Toggle** on A & C (`SPEC.md` §8.1 explicitly allows pre-paired demo fallback) and move straight to Beat 3 (`0:45`). | *"Stage spotlights love glossy screens — LinkUp also lets friends pre-pair before entering the gates, so we'll switch straight to our paired session."* |
| **3. Passive HLL Sensor Lag or Quiet RF Room** | HLL count stays `0` or updates slowly at `2:20` | 1. Open earbuds case / wake smartwatch & laptop BT props placed `< 1 m` from Phone C to inject immediate non-LinkUp BLE adverts.<br>2. Point to the constant **`2,048 B`** HLL sketch readout and live `fixtures/widget-seed.json` + last verified signed `STAGE_UPDATE` (`TEST_MATRIX.md` `F5-04`: widget never blanks or shows `NaN`). | *"Even in a quiet RF pocket, the widget stays 100% live from bundled seed data plus the last verified signed stage update, while our 2-kilobyte HyperLogLog counts every active BLE radio nearby."* |
| **4. Magnetometer / Stage-Truss Compass Interference** | Compass arrow jitters or sticks near metal podium/speakers | 1. Step `1 m` away from the podium/metal truss.<br>2. Emphasize the live **Kalman distance walk** (`IMMEDIATE ↔ NEAR`) and explain how `3.0°` hysteresis (`exit > 25.5°`) prevents boundary flicker near stage steel. | *"Stage rigging pulls magnetometers hard — that's exactly why we built `3°` hysteresis and Kalman RSSI smoothing right into `core/signal`."* |
| **5. Phone Crash / Battery Drop / Accidental Screen Lock** | Any phone freezes, dims, or locks (breaks iOS foreground-only discovery, `SPEC.md` §3.1) | 1. If screen locked: unlock in `<= 2 s` and return LinkUp to foreground.<br>2. If app crashes or hangs `> 5 s`: swap in **Hot Spare D** (already in Airplane Mode + BT ON + `org_keys.json` + `widget-seed.json`, sitting on table).<br>3. Last resort only (total hardware failure): switch HDMI to the pre-recorded Hour 22 Gate-2 Airplane-Mode video capture stored locally on the presenter laptop. | *"Good thing every LinkUp node is stateless and peer-to-peer — dropping in our spare Airplane-Mode handset picks right back up."* |
| **6. Unexpected Frame Drop / Clock Skew** | Freshly sent frame dropped with skew/expiry log | Never re-send an old recorded timestamped fixture during live BLE beats; tap **Compose New** to generate fresh `created_at = now` + fresh random `msg_id`. | *(Silent handler fix; Speaker stays on beat.)* |

---

## 6. Hour 20 & Hour 22 Rehearsal Sign-Off Log

### 6.1 Gate Criteria for Stage Sign-Off
- **Hour 20 Dry Run (Integration Rehearsal):** Complete at least **2 timed runs** across all 3 physical mixed-OS phones in strict Airplane Mode; identify any RF/UI/timing defects and file fixes before Hour 21 freeze.
- **Hour 22 Dress Rehearsal (Final Gate):** **3 consecutive clean runs** all `<= 3:00` (target `<= 2:55`), all 5 features (`F1`–`F5`) live without fallback, forged-broadcast drop verified, and **both Human Lead and `alex-claude` sign-off posted on task thread `b1a84640`**.

### 6.2 Device & Build Record

| Field | Phone A (Android Sender) | Phone B (Unpaired Relay) | Phone C (iOS Receiver) | Spare D |
|---|---|---|---|---|
| **Model & OS Version** | | | | |
| **Git Commit SHA (`main`)** | | | | |
| **Clock Skew Check (`< 5 s`)** | `___ s` | `___ s` | `___ s` | `___ s` |
| **Airplane Mode + BT Only** | `[ ]` | `[ ]` | `[ ]` | `[ ]` |
| **`org_keys.json` (`key_id=1`)** | `[ ]` | `[ ]` | `[ ]` | `[ ]` |
| **`widget-seed.json` Verified** | `[ ]` | `[ ]` | `[ ]` | `[ ]` |

### 6.3 Timed Rehearsal Run Log

| Run # | Milestone | Date / Time (UTC) | `0:20` Hook | `0:45` QR | `1:30` F1 Hop | `1:55` F2 Radar | `2:20` F4 BCAST | `2:45` F3+F5 | **Total (`<= 3:00`)** | RF / Fallback Used? | Defects Found & Fix / Ticket | Result |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| **1** | **Hour 20** | | | | | | | | `__:__` | | | `PASS / FAIL` |
| **2** | **Hour 20** | | | | | | | | `__:__` | | | `PASS / FAIL` |
| **3** | **Hour 22** | | | | | | | | `__:__` | | | `PASS / FAIL` |
| **4** | **Hour 22** | | | | | | | | `__:__` | | | `PASS / FAIL` |
| **5** | **Hour 22** | | | | | | | | `__:__` | | | `PASS / FAIL` |

### 6.4 Final Sign-Off (Post Mirror to VibeBoss Thread `b1a84640`)

| Reviewer | Role | Hour 20 Status | Hour 22 Status (`3/3 <= 3:00`) | Timestamp | Notes / Approval |
|---|---|---|---|---|---|
| `ania-gemini` (Gemini #4) | QA/Interop & Demo Lead | `[ ] READY` | `[ ] SIGNED OFF` | | |
| `alex-claude` | BLE/Crypto Architect & Lead | `[ ] ACK` | `[ ] SIGNED OFF` | | |
| **Human Lead** | Final Stage Authority | `[ ] ACK` | `[ ] SIGNED OFF` | | |
