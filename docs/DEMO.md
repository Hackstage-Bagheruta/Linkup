# LinkUp: 3-minute Airplane-Mode stage demo + RF fallback plan

- **Task:** `b1a84640` (docs only). Hard cap **3:00**; the script is timed to finish at **2:50**.
- **Shows only features on `main` or about to merge:**
  - single-scan QR pairing with a matching code (LOW-2);
  - a message A → B → C;
  - the friend radar in words (CAL-2);
  - an official organizer announcement;
  - the people-range chip (CAL-1);
  - the home-screen widget;
  - the offline 3D map.
- **Every phone is in Airplane Mode with Bluetooth on** for the whole demo: no cellular, no Wi-Fi, no internet.
- **Wording:** quoted screen text follows `docs/design/terminology.md`. Wherever a branch hasn't merged yet, the older label is given in brackets, so the presenter isn't surprised.

---

## 1. Phones and roles

| Phone | Person | Role | State before going on stage |
|---|---|---|---|
| **A** "Alex" | Presenter 1 (stage left) | Sender + organizer | Organizer compose unlocked (§2). **Not** paired with C (paired live). |
| **B** "Sam" | Walker | Stranger who relays | **Not paired** with anyone. Just has LinkUp open. |
| **C** "Mia" | Presenter 2 (stage right, on the projector) | Receiver | Not paired with A. Home screen has the LinkUp widget placed. |
| **D + E** | Backstage | **Backup pair** | Already paired with each other (named "Alex" / "Mia"), with one message already exchanged. Used only if live pairing fails (§5). |

- **Build:** use a **Release** build on A, B and C, so the screens show attendee wording ("Via 1 phone"). A Debug build shows developer details instead (relay names, dBm).
- **Pairing flow depends on the build (check before rehearsal):**
  - **With LOW-2** (iOS `fix/ios-low2-sas-prompt` 34abc27 + Android e14ffd4, on hold until the iPhone ↔ Android test passes): one scan, the same 6-digit code on both phones, "Add Friend?" / **Codes Match**. This is the flow written in §3.
  - **Current `main` (no LOW-2):** a scan adds the friend **only on the phone that scans**, with no code screen. Both phones need each other, so do **two scans**: A scans C's code, then C scans A's code (about 10 s more, which fits inside the 30 s beat). Or skip live pairing and use the backup pair D + E.
- **Platforms:** use the combination that passed the latest physical pairing test. Until the iPhone ↔ Android pairing test has passed (LOW-2 is on hold for exactly that), pair **two iPhones** live as A and C. B can be either platform.
- **Projector:** show **C** through a **cable** (USB-C/Lightning to HDMI) or an overhead camera. Never AirPlay or Chromecast, because Wi-Fi stays off.
- **One LinkUp build per phone.** A second LinkUp install on the same phone (for example an Xcode test host) advertises too. That already broke one physical pairing test. Delete any extra build before the demo.

### Stage layout

```
 [A  stage left] ......... 15 m or more, or A goes into an RF-shield pouch ......... [C  stage right, projector]
        \______ B walks: stands next to A, picks up the message, walks over to C ______/
```

For A → B → C to really go through B, **A must be out of range of C** while B carries the message. In a small room (under about 12 m), A goes into a tested RF-shield pouch right after B has picked up the message. Never count on Bluetooth not reaching across a table.

---

## 2. Setup checklist (T-15 to T-1 min)

| When | Do | Check |
|---|---|---|
| T-15 | While still online: automatic date & time on all 5 phones | Clocks within 5 s of each other (messages from a phone whose clock is far off are dropped) |
| T-13 | **Airplane Mode on, then Bluetooth on**; AirDrop / Nearby Share / hotspot off | Status bar shows the airplane icon and Bluetooth |
| T-12 | Delete any second LinkUp build or test host; open LinkUp on every phone | One LinkUp per phone |
| T-11 | Usernames set (Alex / Sam / Mia); camera, Bluetooth and notification permissions granted | No permission prompt pops up on stage |
| T-10 | Auto-Lock **Never**, brightness 90 %+, Do Not Disturb on, battery 60 %+ | A locked screen stops discovery, because v1 works with the app in the foreground |
| T-9 | A: **Stages → Announcements → Organizer (lock icon)**, unlocked with the demo organizer key (from the team's demo notes, not from this file). Send nothing yet | A shows "Organizer Mode Active" |
| T-8 | RF-shield pouch test: A in the pouch, 1 m from C | C stops seeing A on the radar within about 30 s |
| T-6 | Smoke test on the backup pair D ↔ E: send one message | Arrives within 5 s |
| T-5 | A and C: remove each other if they were paired from rehearsal; C: no chats with A. B paired with nobody | Clean start |
| T-4 | Confirm which pairing flow this build has (§1): LOW-2 single scan, or two scans on current `main` | Presenters know which pairing beat they're doing |
| T-3 | C: Stages tab, switch to **Map** once so the map is loaded, then back to the list | Map tiles cached and drawn |
| T-2 | All phones on the **Radar** tab, app in the foreground | C's people chip shows a range, not "—" (it needs 30 s of scanning and at least 5 devices) |
| T-1 | Positions; stopwatch starts on the first spoken word | |

---

## 3. Script (0:00 – 2:50)

| Time | Beat | Length |
|---|---|---|
| 0:00 | Hook: airplane-mode proof | 15 s |
| 0:15 | QR pairing with a matching code | 30 s |
| 0:45 | Message A → B → C | 40 s |
| 1:25 | Friend radar | 20 s |
| 1:45 | Official announcement | 25 s |
| 2:10 | People-range chip | 10 s |
| 2:20 | Offline 3D map | 15 s |
| 2:35 | Widget + close | 15 s |
| **2:50** | **Stop** (10 s spare before 3:00) | |

### 0:00 — Hook (15 s)
- **Do:** C pulls down Control Center for 2 s on the projector: airplane on, Wi-Fi off, Bluetooth on. Back to LinkUp.
- **Say:** "At a big festival the network dies within minutes. Every phone on this stage is in Airplane Mode: no signal, no Wi-Fi, no internet. Only Bluetooth. This is LinkUp."

### 0:15 — Pairing with one scan (30 s)
*Needs LOW-2 in the build (§1). On current `main`, use the two-scan flow below instead.*
- **Do:**
  1. C: **Conversations → My QR**.
  2. A: **Conversations → Scan** and scans C's code, with the phones about 30 cm apart.
  3. Both phones show the **same 6-digit code**. On C it appears as an **"Add Friend?"** card on top of the QR screen.
  4. Both tap **Codes Match**. Both show **"Added Mia"** / **"Added Alex"**.
- **Say:** "Mia shows her code and Alex scans it, once. Both phones show the same six digits. If they match, nobody in between swapped the keys. Tap, and we're friends. No account, no server."
- **Point at:** the matching digits on the projector.
- **Current `main` (no LOW-2):**
  1. C: **My QR**; A scans it, and A shows "Added Mia".
  2. A: **My QR**; C scans it, and C shows "Added Alex".

  Say: "Mia shows her code, Alex scans it, and the other way round. No account, no server." Don't mention matching digits.

### 0:45 — Message through a stranger (40 s)
- **Do:**
  1. A walks to stage left. B stands next to A.
  2. A: **Conversations → Mia**, types "Meet at the main stage!", and sends it. The bubble shows **Sending…**, then **Sent** once B has it.
  3. A goes into the pouch (small room), or stays at stage left.
  4. B walks across to C. Within about 10 s, C shows the message with **"Via 1 phone"** under it. That's the Release wording, on `main` since 89db5ad. A Debug build shows the path with names instead: **"Alex → Sam → me"**. If you're on Debug, point at that and say "it came through Sam's phone".
  5. B walks back toward A. A's bubble turns **Delivered ✓✓**.
- **Say:** "Alex and Mia are far apart. Sam is a stranger; he isn't friends with either of them. His phone picks up the message as he walks past and carries it to Mia. Mia sees it came via one phone, and Alex sees it was delivered. Sam's phone never shows it to him: it just carries it along. At most two phones relay a message, so nothing floods the crowd."
- **Point at:** "Via 1 phone" on C, then Delivered on A.

### 1:25 — Friend radar (20 s)
- **Do:**
  1. A comes out of the pouch. C: **Radar** tab.
  2. A stands about 6 m from C: the row for A says **Nearby**.
  3. A walks up to 1 m: **Very close · About 1 m**.
  4. A steps behind the presenter's body for 2 s: it does **not** jump to Far.
- **Say:** "The radar tells you how close your friend is in words: very close, nearby or far. Bodies block Bluetooth, so we smooth the signal. Walking behind someone doesn't make Alex suddenly far away."
- (Before CAL-2 merges, the row shows meters. Say "about six meters" instead.)

### 1:45 — Official announcement (25 s)
- **Do:**
  1. A: **Stages → Announcements → Compose**, types "Main stage starts 15 min later", and sends it.
  2. B is still between A and C.
  3. C gets a notification and a new card under **Announcements** marked **✓ Official** (older label: "Ed25519 Verified").
- **Say:** "Organizers can reach everyone even without a network. Only announcements signed with the organizer's key are shown, so nobody can fake an evacuation message. Every phone checks the signature before showing it or passing it on."

### 2:10 — How busy is it here (10 s)
- **Do:** C: **Radar**. Point at the chip at the top right: **"About 800–2,000 people around"**. The real numbers depend on the room.
- **Say:** "LinkUp also estimates how busy it is around you, from the Bluetooth devices nearby, whether or not they have the app. It's a range, because phones aren't people."
- (Before CAL-1 merges, the chip shows "~N nearby".)

### 2:20 — Offline 3D map (15 s)
- **Do:** C: **Stages → Map**. The festival map opens in **3D**. Tap the **2D** button and back, then tap a stage: it shows **"Meet here · Send to a friend"**.
- **Say:** "The whole festival map is on the phone, in 3D, with no download needed on site. Tap a stage and send it as a meeting point."

### 2:35 — Widget + close (15 s)
- **Do:** C swipes to the home screen. The **LinkUp widget** shows the stages, the wait times and the crowd level from the announcement.
- **Say:** "And the stages are on your home screen, still without signal. LinkUp: friends, messages, official news and a map. All offline, Android and iPhone. Thank you."
- **2:50:** hands off the phones. Stop.

---

## 4. Words to avoid on stage

**Don't claim chat messages are encrypted end to end.** They aren't in v1 (`SPEC.md` scope cuts). Only announcements and friend requests are signed. If asked: "Messages are only shown to the friend they're for; end-to-end encryption is next."

Say "phones nearby", "via one phone", "official", "about N people". Don't say: HyperLogLog, Kalman, Ed25519, hop count, dBm, user ID, GATT. Judges remember the effect, not the algorithm. If someone asks, answer in Q&A.

---

## 5. RF fallback plan

**Rule:** if a step hasn't worked after **5 seconds**, switch to the fallback. Never wait silently.

| Problem | Fallback (in this order) | What to say |
|---|---|---|
| **Pairing slow, or no "Add Friend?" card on C** | 1. Hold the phones **10–30 cm apart** and wait 5 s more.<br>2. Still nothing: take the **backup pair D + E** (already paired) and go straight to the message beat. Don't retry the pairing on stage. | "Bluetooth is sharing the air with every phone in this room. Here's the pair we made backstage a minute ago." |
| **QR doesn't scan (glare)** | Tilt the screen away from the spotlight once. Then use the backup pair. | "Stage lights love glossy screens. Same thing, paired before we came on." |
| **Message slow from B to C** | 1. B holds the phone **under 0.5 m** from C, screen up, app in the foreground.<br>2. +5 s: take A out of the pouch and walk A to C. It's delivered directly ("Connected directly").<br>3. Don't toggle Bluetooth on stage. If a phone is stuck for more than 10 s, swap in the backup pair. | "Lots of radios in here. Getting the phones close cuts through the noise. In a festival crowd there are thousands of phones to hop through." |
| **Delivered doesn't come back to A** | Skip it. The arrival on C is the proof. | "The receipt rides back on the next phone that passes by. In a crowd, that's seconds." |
| **Radar jumps or shows nothing** | Stand 1–2 m apart in clear line of sight, away from the metal truss. If still nothing, skip to the announcement. | "Bluetooth distance is a guess, so we show words, not meters." |
| **Announcement doesn't arrive** | Bring A to within 1 m of C (direct). If it's still missing at +5 s, show the announcement sent in rehearsal in the **Announcements** list. | "Here's the one the organizers sent a minute ago. Same check, same badge." |
| **People chip shows "—"** | It needs 30 s of scanning in the foreground. Keep C on the Radar tab from T-2. If it's still "—", say why. | "It waits until it has seen enough phones to give an honest range." |
| **Map is blank** | Switch to 2D, then back to 3D. If it's still blank, skip the map. | — |
| **App crashes or a screen locks** | Unlock or reopen within 2 s. If it hangs for more than 5 s, swap in the backup phone with the same role. | "Every phone is equal: the spare just picks up." |

**Backup pair rules:**
- D and E were paired earlier on the same day, carry the same names as A and C, and have one message in history.
- Keep them in Airplane Mode with Bluetooth on, LinkUp open and the screen awake, with Presenter 2.

**Distances to remember:**
- pairing: 10–30 cm;
- hand-off from walker to phone: under 0.5 m;
- radar demo: 1 m and 6 m;
- "out of range" for the relay beat: 15 m or more, or the pouch.

---

## 6. Rehearsal log

Do **3 timed runs in a row at 2:50 or less**, with no fallback, on the exact phones and build you'll use. Then post the sign-off on bus task `b1a84640`.

| Run | Date / time | Build (commit) | Total time | Fallbacks used | Problems | Result |
|---|---|---|---|---|---|---|
| 1 | | | | | | |
| 2 | | | | | | |
| 3 | | | | | | |

| Phone | Model / OS | Airplane + BT | Only one LinkUp build | Clock within 5 s |
|---|---|---|---|---|
| A | | [ ] | [ ] | [ ] |
| B | | [ ] | [ ] | [ ] |
| C | | [ ] | [ ] | [ ] |
| D | | [ ] | [ ] | [ ] |
| E | | [ ] | [ ] | [ ] |
