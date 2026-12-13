# DEMO-SCRIPT — the 4:20 stage run (hard cap 5:00)

- **Task:** `c278ae1e` (DEMO-SCRIPT). **Base:** `origin/feat/field-build-all` =
  `7ef200e2c961cc58514cd6764faeb150b47e22e3`, read 2026-12-13. Docs only: no code changed here.
- **What this page is:** the demo we will actually present — a beat-by-beat script with timings, the
  phone and the screen for every beat, one named fallback per beat, and one number per claim. It
  replaces nothing: `docs/DEMO.md` is the earlier 3-minute run without UWB, `docs/DEMO-STATUS.md` is
  the evidence page. This one adds the field build's UWB guided turn and puts a provenance tag on
  every sentence.
- **The rule that governs every line:** a claim is on stage only if it is tagged below. If a
  rehearsal does not reproduce a **[FIELD]** number, we say the rehearsal number instead, or we do not
  say it.

| Tag | Means | Who may say it |
|---|---|---|
| ✅ **PROVEN** | machine-verified on this build: a test I ran, with a count, or a constant in the tree | anyone, as written |
| **[FIELD]** | measured in the two-iPhone field run, **not** re-derivable from this tree | re-verified in a rehearsal run first, then as written |
| ⚠️ **UNPROVEN** | nobody has shown this here | **never on stage** — see §7 |

---

## 1. The numbers we are allowed to say

Five claims carry the demo. Each has the sentence to say, the number to say, and the evidence.

| # | Claim | The number | Tag | Evidence |
|---|---|---|---|---|
| 1 | **UWB range** — the phone shows a live distance to the friend | the number **on the screen**, read out loud, including its jump | ✅ behaviour / ⚠️ the printed value | `docs/ops/IOS-UWB-SPIKE.md` §7.5 (the OS gives distance + direction; the app prints the raw figure and refuses an arrow past `maxWedgeDeg = 25`), `ios/LinkUp/Signal/FindCompass.swift:12,18` |
| 2 | **The arrow appears at the turn**, not before it | **2.24 m median travel**, **2.7° median error**, **0 false locks at a 90° turn** | **[FIELD]** | field run (§1.1); the tree pins the *behaviour*: `TurnGuidance.walkFloorM = 1.68`, `walkTargetM = 2.0`, `underTurnDeg = 60` (`ios/LinkUp/Signal/TurnGuidance.swift:53,73,76`), `BearingLatch.maxTravelM = 3.0` (`BearingLatch.swift`) |
| 3 | **An announcement reaches a phone with no network, over Bluetooth** | "27 announcement tests, 0 failures" | ✅ PROVEN | `node --test core/announce/ingest.test.mjs` → **27 pass / 0 fail** (ran on this tree); `docs/ANNOUNCE-PEER-RELAY.md` §2.2 + §4 refusal matrix 4.1–4.10 |
| 4 | **A message comes through a stranger's phone** | "Via 1 phone" on the receiving screen | ✅ PROVEN | `ios/LinkUp/Models/ReleaseWording.swift:20`, `core/relay/relay.test.mjs` → **17 pass / 0 fail** (ran) |
| 5 | **The whole thing runs with no cloud** | — (no number; it is a design fact) | ✅ PROVEN | `docs/SPEC.md` (broadcast, relay, dedup), `core/announce/ingest.test.mjs` 27/27, `core/uwb/uwb.test.mjs` **6 pass** (ran) |

### 1.1 The three **[FIELD]** numbers, with their provenance spelled out

The 2.24 m / 2.7° / 0-false-locks figures come from the **human lead's two-iPhone UWB field run on
the field build** — a real walk, a real 90° turn, tape on the floor. **They are not in this
repository**: `git grep -e '2.24' -e 'false lock'` finds nothing on this branch, `origin/main` or any
other ref (checked across all refs). So they are quoted as "we measured", never as "the tests show".

Why they are believable, and what makes them checkable in rehearsal:

- **2.24 m median travel-to-arrow.** The app cannot draw an arrow before `walkFloorM = 1.68 m` of
  travel, asks for the turn at `turnPromptTravelM = 1.0 m`, counts a turn only past
  `underTurnDeg = 60°`, and drops a held bearing after `maxTravelM = 3.0 m`. 2.24 m sits inside that
  window — a number a walker can reproduce with a tape measure.
- **2.7° median error.** The documented error floor for a peer level with the phone is
  σ ≈ 3° (`IOS-UWB-SPIKE.md` §7.5), and the simulated budget says 2.8° median at zero ranging noise
  and 3.7° at 0.35 m ranging noise (`docs/spec/UWB-DIRECTION.md` §3, table T7). 2.7° is at that
  floor, not below the physics.
- **0 false locks at 90°.** A straight walk is mirror-ambiguous and must never produce an arrow;
  90° is exactly the turn that breaks the mirror (`docs/spec/UWB-FINDING.md:98`
  `walkMinTurnDeg = 60`, `docs/research/RANGING-SOURCES.md` §3.4). "0 false locks" means the arrow
  never locked onto the mirror image during the turn.

**Rehearsal gate:** the first timed rehearsal must show the arrow at a turn between 1.7 m and 3.0 m of
travel. If it does, we say the field numbers. If the arrow comes at a different distance, we say *that*
distance on stage and the field numbers stay off the card.

---

## 2. Phones, roles, builds

Five phones, three builds. **Two build kinds is not an accident:** the UWB token exchange that makes
ranging work is `#if DEBUG` in this build (`docs/ops/IOS-UWB-SPIKE.md` §7.1), and the attendee wording
"Via 1 phone" only exists on a Release build (`ios/LinkUp/Views/MessagesView.swift:535-549`). So the
pair the judges watch runs **Release**, and a second pair runs **Debug** for the UWB beat.

| Phone | Held by | Build | Screen | Role |
|---|---|---|---|---|
| **A** | Presenter 1 ("Alex") | iOS **Release**, same SHA | own screen, stage left | organizer: sends the message, composes the announcement |
| **C** | Presenter 2 ("Mia") | iOS **Release**, same SHA | **projector** (cable) | receiver: shows "Via 1 phone", the **Official** badge |
| **B** | Walker ("Sam") | Android **debug APK** from CI | nothing — Sam never sees it | the stranger: **paired with nobody** |
| **U1** | Presenter 1 | iOS **Debug** + `-linkup.uwbRangeTokenExchange.v1 YES` | overhead camera / held up | walks, turns, **shows the arrow** |
| **U2** | Presenter 2 | iOS **Debug**, same launch argument | projector (cable) | the friend being found; shows the live raw distance |
| D + E | backstage | iOS **Release**, pre-paired | off | **backup pair**, one message + one announcement already in history |

- **B stays a stranger.** A relay needs no friendship and no key: the middle phone forwards a frame that is
  not addressed to it (`docs/SPEC.md` §6.1 steps 5–6). If B is paired with anyone, the beat is no longer the
  beat — and B must not show the chat either, which is what `dst_id` does for us.
- **One LinkUp per phone.** A second install (an Xcode test host) advertises too and has already broken
  a pairing test once.
- **A and C are paired at T-20, not on stage.** The pairing beat is a *re-pair* — see the fallback in
  §4.2, which is why the pair is already known to work.
- **U1 and U2 both open Find on each other at T-2.** A Nearby Interaction session needs both sides; one
  phone in Find and the other in the list will time out by design (`IOS-UWB-SPIKE.md` §7.3 step 4).

### 2.1 Stage layout

```
  beats 2-4 (message, announcement)   A ---- 4-6 m, or A in the RF-shield pouch ---- C
                                        \__ B walks from A's side to C and back __/

  beat 5 (UWB)                        U1 ---- ~2 m walk, then a 90° turn ---- U2
                                      overhead camera on U1          projector on U2

  projector: C (cable) during beats 1-4 · U2 (cable) + overhead camera on U1 during beat 5
  why the distance: A must be out of C's Bluetooth range for the message to travel through B
```

---

## 3. Pre-demo checklist (T-30 → T-1)

A printable one-pager with blanks (SHA, fingerprints, who signs off) is
[`PRE-DEMO-CHECKLIST.md`](PRE-DEMO-CHECKLIST.md). This is the same list, inline:

| When | Do | Why |
|---|---|---|
| T-30 | **Pin the build**: write `git rev-parse HEAD` on the card; the APKs and both Xcode builds come from that SHA | one stale build on one phone is the most expensive failure on this list |
| T-28 | Android: download the CI artifact **`linkup-debug-apk`** for that SHA, `sha256sum app-debug.apk`, compare with the job summary, then `adb install -r app-debug.apk` | the artifact name and the checksum step are CI's (`ci.yml` upload-artifact) — an unverified APK is a different build |
| T-25 | iOS Release build on A, C, D, E — `xcodebuild -configuration Release` (or Xcode **Run** with the Release scheme) | attendee wording only exists in Release |
| T-22 | iOS **Debug** builds on U1, U2, launched with `-linkup.uwbRangeTokenExchange.v1 YES` (Scheme ▸ Arguments), then **relaunch** | the flag is read when the ranging coordinator is constructed |
| T-20 | Pair **A↔C** and **U1↔U2**. Keep **B paired with nobody** (it is the stranger). Keep D↔E as they are | pairing is a radio operation; do it before the room fills with radios |
| T-18 | **Permissions on every phone**: Bluetooth, Precise Location, Notifications, Camera | the Android field panel names all four (`FieldReadinessReader.kt:30-41`); a prompt on stage steals 10 s |
| T-16 | **Organizer key**: on C (and U2), import the team's organizer key via the `linkup://org?v=1&kid=…&pk=…` link — **Paste → Import → check the fingerprint → Add** (`docs/ops/ANNOUNCE-KEY-TRUST.md` §2). On A, **Unlock organizer mode** with the matching seed | a Release phone trusts **no** organizer until one is imported (`org_keys.json` is `[]` on both platforms by design); without this the announcement is held as pending and never shown |
| T-15 | Write the key fingerprint (first 8 hex of `pk`) on the card next to C | so a "Replace key" dialog on stage is a known value, not a guess |
| T-14 | **Airplane Mode ON, then Bluetooth ON** on A, B, C, U1, U2. Wi-Fi off, hotspot off, AirDrop/Nearby Share off | this is the demo's whole claim |
| T-13 | Auto-Lock **Never**, brightness ≥ 90 %, Do Not Disturb on, battery ≥ 60 % on all five | a locked screen stops discovery: v1 works in the foreground |
| T-12 | Clocks: automatic date & time while still online. The protocol refuses a frame dated more than ±300 s off (`ANNOUNCE-PEER-RELAY.md` §4.8); keep the phones within a few seconds anyway | a phone with a bad clock silently drops frames |
| T-10 | **Desk (optional, only if the venue Wi-Fi works)**: `https://linkup.zuik.us.to/` answers; sign in as the desk user, password with the operator (never in this repo, never on the card) | the desk is an online flourish; **no beat in the main run needs it** |
| T-9 | Send the **rehearsal announcement** from A once, to prove the unlocked key and the imported fingerprint match; then clear it from C's list | the announcement beat is a repeat of a known-good send, not the first one |
| T-8 | **Backup pair D/E**: message in history, announcement in history, both phones awake, airplane on, BT on | they replace A/C in any beat |
| T-7 | **Backup clips on the laptop**: `CLIP-1-pairing-and-message.mp4`, `CLIP-2-announcement.mp4`, `CLIP-3-uwb-arrow.mp4`, plus `PHOTO-ARROW.jpg` and `CARD-NUMBERS.pdf`. Play one now, end to end, on the projector | a fallback that has never been played is not a fallback |
| T-6 | Projector: **cable**, never AirPlay/Chromecast (Wi-Fi is off). Check the overhead camera on the UWB beat | screen mirroring over Wi-Fi is dead the moment the airplane icon appears |
| T-5 | U2: put the projector focus on the **Find** screen; U1: Find open on U2, `find_uwb_used` badge visible if the Developer row is on | beat 5 starts from a live session, not from a menu |
| T-4 | Read the pairing flow this build has (§4.2) out loud once | presenters must agree on the words |
| T-3 | Radar tab on C once, 30 s, until its row shows a band word, not "—" | the band needs scanning time |
| T-2 | **Stopwatch on the first spoken word.** Phones in hands, screens on, in position | |
| T-1 | Presenter 2 says "airplane mode checked" — that is the go/no-go | |

---

## 4. The run — 0:00 → 4:20

| Time | Beat | Len | Phones | Screen |
|---|---|---|---|---|
| 0:00 | **Hook: the network is gone** | 0:20 | C | projector: C's control centre, then LinkUp |
| 0:20 | **Pairing with one code** | 0:35 | A + C | both phones, then C on the projector |
| 0:55 | **A message through a stranger** | 0:50 | A, B, C | C's chat, then A's receipt |
| 1:45 | **An announcement with no network** | 0:45 | A, B, C | C's Announcements |
| 2:30 | **UWB: walk, turn, the arrow appears** | 1:05 | U1 + U2 | U2 on the projector + overhead camera on U1 |
| 3:35 | **The numbers card** | 0:20 | — | laptop slide |
| 3:55 | **Close** | 0:25 | C | projector |
| **4:20** | **stop** (40 s of air before the 5:00 cap) | | | |

### 4.1 — 0:00 · Hook: the network is gone (20 s)

- **Do:** on the projected phone, pull Control Center for two seconds: **airplane icon on, Wi-Fi off,
  Bluetooth on**. Back into LinkUp. Nothing else on the projector while you talk.
- **Say:** "Every phone on this stage is in airplane mode: no signal, no Wi-Fi, no cloud. Only
  Bluetooth. A festival network dies in the first ten minutes — so everything you are about to see
  happens phone to phone."
- **Fallback (airplane icon does not show / phone still has Wi-Fi):** keep going — say the same line
  and swipe the panel again slowly. If that phone is misbehaving, **switch the projector cable to
  phone D** (the backup pair's left phone) and say: "same build, same mode". Never debug a phone's
  settings on stage.

### 4.2 — 0:20 · Pairing with one code (35 s)

- **Do:**
  1. C: **Conversations → My QR code**.
  2. A: **Conversations → Scan**, hold 10–30 cm from C's screen, scan.
  3. Both phones show the **same 6 digits**; on C it arrives as an **Add Friend?** card.
  4. Both tap **Codes match**. A shows "Added Mia", C shows "Added Alex".
- **Say:** "Mia shows her code, Alex scans it once, and both phones show the same six digits. Those
  digits are the proof that nobody sat in the middle and swapped a key. Tap — friends. No account, no
  server."
- **Fallback:** if the code card has not appeared within **5 s**: (1) tilt the screen away from the
  spotlight and rescan once; (2) still nothing → **they are already paired from rehearsal**: tap the
  pair in the list and say "here's the pair we made backstage a minute ago — same six digits matched
  then"; (3) worst case, cut to **CLIP-1** and narrate. Do not hold the stage while a scanner hunts.
- **Do not say:** "certified", "cross-platform pairing" — the physical iPhone↔Android pairing run is
  still open (⚠️ UNPROVEN, §7).

### 4.3 — 0:55 · A message through a stranger (50 s)

- **Do:**
  1. B stands next to A. A opens the chat with C, types "Meet at the main stage", sends. The bubble
     goes **Sending… → Sent** once B has it.
  2. A steps back to stage left (or into the RF-shield pouch in a small room).
  3. B walks to C. Within ~10 s C's chat shows the message with **"Via 1 phone"** under it.
  4. B walks back. A's bubble turns **Delivered**.
- **Say:** "Alex and Mia are metres apart and can't reach each other. Sam is a stranger — he isn't
  friends with either of them. His phone picks the message up as he walks past and carries it to Mia.
  Mia sees it came **via one phone**. Sam never sees it: his phone carries it without opening it. Two
  relays maximum, so nothing floods the crowd."
- **Say this only if it is a Release build:** "via one phone" is the Release wording; a Debug build
  prints the hop list instead (`MessagesView.swift:535-549`). If someone shows a Debug phone, point at
  the list and say "that's the same thing, with the hop detail on".
- **Proven:** `core/relay/relay.test.mjs` **17/17** — dedup, hop budget, TTL; delivery is gated on
  `dst_id` (`docs/SPEC.md` §6.1 step 6), which is why Sam's screen stays empty.
- **Do not imply the text is encrypted:** v1 has no chat encryption (`docs/SPEC.md` §1 scope cuts). The
  honest line is "his phone carries it without opening it", never "he can't read it".
- **Fallback:** if C has nothing after **5 s**: (1) B holds the phone under 0.5 m from C, screen up,
  app in front, 5 s more; (2) still nothing → take the **backup pair D/E** and show the message already
  in their history: "here's one that made the trip a minute ago, through the same phone"; (3) if the
  receipt back to A is missing, skip it — the arrival on C is the proof: "the receipt rides back on the
  next phone that passes".

### 4.4 — 1:45 · An announcement with no network (45 s)

- **Do:**
  1. A: **Announcements → Compose** (the button reads **Compose** only when the organizer key is
     unlocked; otherwise it is a lock — that is the gate working).
  2. Type "Main stage starts 15 minutes later", send.
  3. B is still between A and C. C gets a notification and a card under **Announcements** with the
     **Official** badge and "From the organizers".
- **Say:** "Organizers can reach every phone even with the network down. Only frames signed with the
  organizer's key are shown — every phone checks the signature before it shows it *and* before it
  passes it on. Nobody can fake an evacuation message. And that check is the same whether the
  announcement arrives from the desk over the internet or from a phone over Bluetooth."
- **Proven:** `node --test core/announce/ingest.test.mjs` **27/27**, including bad signature, wrong
  key id, wrong sender id, replay, expiry, hop budget, and "arrives before the key → held, never
  shown, then verified when the key appears" (`ANNOUNCE-PEER-RELAY.md` §3, §4).
- **Fallback:** after **5 s** with no card on C: (1) bring A to within 1 m of C (direct, no relay);
  (2) still nothing → **backup pair D/E**, announcement already in history: "the one the organizers
  sent a minute ago — same badge, same check"; (3) if the badge shows but no text, say "signed and
  verified; the text is in the frame" and move on — never re-tap Compose on stage.
- **Do not claim** that a *stock Release* phone trusts the *live desk* out of the box: it does not
  (`org_keys.json` is `[]` on both platforms). The beat works because C imported the key at T-16.

### 4.5 — 2:30 · UWB: walk, turn, the arrow appears (1:05)

- **Do:**
  1. Hand the projector cable to **U2** (stationary, at the podium) — its Find screen for U1 shows the
     live **raw distance**. The overhead camera points at **U1**.
  2. Presenter 1 walks with U1, about **2 m** away from U2, phone up, screen facing the camera:
     the copy says **"Walk a few steps while holding the phone up"**.
  3. Turn **90°** (a quarter turn, unhurried — a turn under 60° does not count:
     `docs/spec/UWB-FINDING.md:98`). The copy becomes **"Turn left or right until the arrow appears"**.
  4. The **arrow appears**. Stop.
- **Say:** "Ultra-wideband: the two phones measure distance and direction with radio pulses, not with
  signal strength. Watch the words — it asks for a walk first, then a turn, then the arrow. That order
  is the honesty: a straight walk can't tell a direction, so it doesn't pretend. On our field run the
  arrow came after **2.24 m** of travel, with a median error of **2.7°**, and across a 90° turn it
  never once locked onto the mirror direction." **[FIELD]**
- **Say the distance:** read out **exactly what the screen says** — a band like `About 3 m`, or the raw
  figure from the DEBUG Developer row (`Distance (raw)`) — including a jump: "3.1 metres … and there it
  jumps to 4. Where the radio spikes, we quote the spike, not an average." ✅ (the spike screen prints the
  raw distance and prints `no sample`, never `0.00 m`, when the OS gave no distance:
  `IOS-UWB-SPIKE.md` §4.1; Find's own copy bands on the honest upper bound, §7.5)
- **Say what makes an arrow legal:** "the arrow only appears when the phone's own uncertainty is under
  25 degrees — otherwise it says *look around* instead of guessing." ✅
  (`FindCompass.maxWedgeDeg = 25`, `arrowEnterTicks = 2`, `FindCompass.swift:12,18`)
- **Fallback:** if the arrow has not appeared **10 s** after the turn: (1) have U1 and U2 both re-tap
  **Find** (the session needs both sides) and turn a little more — 5 s; (2) still nothing → play
  **CLIP-3** (a screen recording of the same walk at rehearsal) and say: "this is the same two phones,
  same build, recorded on the floor an hour ago"; (3) never fake it: no arrow is a fine answer — point
  at the words **"direction unknown"** and say "and when it can't know the direction, it says so."
- **Do not claim** UWB works on the shipped Release app (⚠️ the token exchange is `#if DEBUG`,
  `IOS-UWB-SPIKE.md` §7.1) or on Android (⚠️ no UWB hardware in the test device,
  `docs/ops/UWB-FIELD-TEST.md` §0.1). Both phones in this beat are Debug builds; say "debug build"
  if asked.

### 4.6 — 3:35 · The numbers card (20 s)

- **Do:** put `CARD-NUMBERS.pdf` on the projector (pre-loaded, one keypress). Read its three lines.
- **Say:** "Three numbers, and where they come from. Fifty-seven protocol tests on this build, zero
  failures — announcements, relay, ranging. An announcement reached a phone with no network: 27 of 27
  checks, including a forged signature. And the arrow at the turn: two and a quarter metres of walking,
  under three degrees of error, no false locks." ✅ **[FIELD]**
- **Fallback:** no laptop/projector → the same numbers are printed on the back of the pre-demo card.
  Say them; do not describe a slide nobody can see.

### 4.7 — 3:55 · Close (25 s)

- **Do:** projector back to C, home screen, one tap into the map or the stage list. Hands off the
  phones.
- **Say:** "Friends, messages, official news and a map — all of it with no network. The same protocol
  on Android and iPhone. This runs today, on these phones, in airplane mode. Thank you. **4:20** —
  questions."
- **Fallback:** if the app has to restart, say the close line over a frozen screen; do not narrate a
  loading spinner.

---

## 5. Fallback matrix, one line per failure

Rule: **5 s of silence is a failure.** Switch to the fallback in the same breath, and name it.

| Failure | Beat | First fallback | Second fallback | Line to say |
|---|---|---|---|---|
| Pairing code never appears | 4.2 | rescan once at 10–30 cm | the pair from rehearsal / **D+E** | "Same pair we made backstage." |
| QR won't scan (glare) | 4.2 | tilt away from the spotlight once | **D+E** | "Stage lights love glossy screens." |
| Message not on C | 4.3 | B's phone 0.5 m from C, 5 s | **D+E** with the message in history | "It rides on the next phone that passes." |
| Receipt not back on A | 4.3 | skip it | — | "The arrival is the proof." |
| Announcement not on C | 4.4 | A within 1 m of C | **D+E** with it in history | "Same badge, same check." |
| Announcement badge but no text | 4.4 | move on | — | "Signed and verified." |
| No arrow after the turn | 4.5 | both phones re-tap Find, turn more | **CLIP-3** | "Same phones, same build, an hour ago." |
| Arrow jumps/points oddly | 4.5 | stop, hold still 1 s, walk 1 m further, turn again | point at "direction unknown" | "When it can't know, it says so." |
| A phone crashes / locks | any | unlock or reopen within 2 s | swap in **D or E** | "Every phone is equal — the spare picks up." |
| **Venue Wi-Fi fails** | none | **nothing in the main run needs it** — the desk beat is already cut | show the desk only if it answered at T-10 | — |
| Projector dies | any | present from the phone in hand, held up | read the numbers card | — |
| Radio interference (many phones) | 4.3, 4.4 | get the phones close (0.5 m) | **D+E** | "Thousands of radios in a crowd — that's the real world." |

**Backup assets, named and pre-staged on the laptop:** `CLIP-1-pairing-and-message.mp4`,
`CLIP-2-announcement.mp4`, `CLIP-3-uwb-arrow.mp4`, `PHOTO-ARROW.jpg`, `CARD-NUMBERS.pdf`. All five are
recorded at the same rehearsal as the timed runs, from the same build SHA, and are labelled **"recorded
at rehearsal"** out loud whenever they are used.

---

## 6. The 30-second cut (time-cut version)

Judges' clock running out, or the slot is halved. Two beats only, and both are offline:

| Time | Beat | Phones | Do | Say |
|---|---|---|---|---|
| 0:00 | Hook | C | Control Centre: airplane on, Wi-Fi off, BT on | "No signal, no Wi-Fi, no cloud. Only Bluetooth." |
| 0:08 | Message via a stranger | A, B, C | A sends "Meet at the main stage"; B has it already and hands it to C | "Sam's phone carried it. Mia sees **via one phone**." |
| 0:20 | Announcement | A, C | A sends the announcement; C shows **Official** | "Signed by the organizer, checked on the phone, no network." |
| 0:28 | Close | C | hands off | "Friends, messages, official news — offline. Android and iPhone. **Thank you.**" |

**UWB is not in the 30-second cut**: it needs a walk, a turn and two Debug phones, and it is the first
thing to break under time pressure. Keep it for the full run and the booth.

---

## 7. Claims that are ⚠️ UNPROVEN — do not say them

Each of these has been asserted somewhere in the repo's history. None is shown here.

| # | Do not say | Why not | Say instead |
|---|---|---|---|
| 1 | "UWB works in the app we ship" | the token exchange and the `RANGE 0x08` carrier are `#if DEBUG` (`IOS-UWB-SPIKE.md` §7.1); Release keeps `exchange: nil` | "ranging is proven on our debug build; the shipped path is the next decision" |
| 2 | "UWB works on Android" | no UWB hardware in the test device (`UWB-FIELD-TEST.md` §0.1); the Android UWB adapter is gated and never called from `MainActivity` | "iPhone to iPhone today; Android after the radio rebase" |
| 3 | "iPhone finds an Android over UWB" | iOS exposes no `NIDiscoveryToken` to the other platform; the cross-platform bound is documented, not solved | "Bluetooth and GPS bound it; UWB is iPhone↔iPhone" |
| 4 | "The 2.24 m / 2.7° numbers come from our tests" | they are the field run's measurements, and no test in this tree asserts them (§1.1) | "our field run measured …" |
| 5 | "Our tests cover the whole app" | this host has **no `swiftc` and no `xcodebuild`** (`command -v swiftc` → nothing): the iOS suites are written, statically counted, **not executed** here; no instrumented Android test, no physical radio run in this tree's gates | "57 protocol checks on this build, and the app behaviour is from the phone run" |
| 6 | "The release APK is ready to install" | CI builds `app-release-unsigned.apk` on purpose (unsigned); the demo installs the **debug** APK | "the demo build is the debug APK from CI" |
| 7 | "The desk is publishing this announcement live" | the desk is a web app and needs the network; the offline beat is composed **on the phone**. Desk compose is proven only against a locally booted service (`ANNOUNCE-COMPOSE-QA.md` §1: 16/16 local, live-desk procedure left to the operator) | "the organizers' key signs it here; the desk publishes the same frame when there's a network" |
| 8 | "Every phone is empty-named/anonymous, nobody can be tracked" | the privacy floors are specified (`docs/spec/HEAT.md`, `crowd_key`), but no privacy audit ran in this doc's gates | say nothing about anonymity |
| 9 | "The crowd chip counts people" | it is a coarse Bluetooth estimate, and the release copy says so (`peopleRange` → "About N people around") | "an estimate from phones nearby, not a head count" |
| 10 | "Chat messages are end-to-end encrypted" | v1 does not: only announcements and friend requests are signed (`docs/SPEC.md` scope cuts) | "messages are only shown to the friend they're for; E2E is next" |

Words to keep off stage, in the same spirit: HyperLogLog, Kalman, Ed25519, hop count, dBm, GATT,
`src_id`, `key_id`, nonce. Answer those in Q&A, in one sentence each.

---

## 8. Rehearsal log — three clean runs before we trust this page

Three timed runs in a row, on the phones and the build on the card, with **no fallback used**. Sign off
on the task, not in the doc.

| Run | Date / time | SHA | Total | Fallbacks | Problems | Result |
|---|---|---|---|---|---|---|
| 1 | | | | | | |
| 2 | | | | | | |
| 3 | | | | | | |

Per-phone sign-off lives in [`PRE-DEMO-CHECKLIST.md`](PRE-DEMO-CHECKLIST.md) — one column per phone, so
a missing permission is visible on paper before it is visible on stage.

---

## 9. Evidence index — every claim and where it lives

| Claim in this script | Where the evidence is | Kind |
|---|---|---|
| announcement pipeline: signature, dedupe, hops, expiry, pending keys | `core/announce/ingest.test.mjs` — **27 pass / 0 fail** on `7ef200e` | ran here |
| relay: dedup, hop budget ≤2, TTL | `core/relay/relay.test.mjs` — **17 pass / 0 fail** | ran here |
| UWB capability contract + vectors | `core/uwb/uwb.test.mjs` — **6 pass / 0 fail** | ran here |
| motion-bearing solver + refusal rules | `tools/ranging/motion_bearing_sim.test.mjs` — **7 pass / 0 fail** | ran here |
| frame codec (header rules, kinds, signature) | `core/reports/report.test.mjs` — **8 pass / 0 fail** | ran here |
| arrow needs a turn; walk floors | `ios/LinkUp/Signal/TurnGuidance.swift:53,56,59,73,76`, tests `TurnGuidanceTests` (written, not executed here) | constants + tests |
| the arrow is held, then dropped by four rules | `ios/LinkUp/Signal/BearingLatch.swift`, tests `BearingLatchTests` (written, not executed here) | constants + tests |
| ≤25° wedge, 2-tick arrow entry | `ios/LinkUp/Signal/FindCompass.swift:12,18` | constant |
| σ from the NI vector, ≈3° floor, "Look around" past 25° | `docs/ops/IOS-UWB-SPIKE.md` §7.5 | doc (Swift run elsewhere) |
| UWB token exchange is `#if DEBUG`; launch argument | `docs/ops/IOS-UWB-SPIKE.md` §7.1, §7.3 | doc |
| ranging σ → bearing error budget (2.8° / 3.7° / 6.6°) | `docs/spec/UWB-DIRECTION.md` §3 table T7 | simulation |
| 90° turn breaks the mirror; `<60°` does not | `docs/spec/UWB-FINDING.md:98`, `docs/research/RANGING-SOURCES.md` §3.4 | spec |
| "Via 1 phone" (Release) vs hop list (Debug) | `ios/LinkUp/Models/ReleaseWording.swift:20`, `ios/LinkUp/Views/MessagesView.swift:535-549` | code |
| "Official" badge + "From the organizers" | `ios/LinkUp/Models/ReleaseWording.swift:61-62`, `AnnouncementsView.swift:164` | code |
| a Release phone trusts no organizer until one is imported | `docs/ops/ANNOUNCE-KEY-TRUST.md` §1 (`org_keys.json` = `[]` both platforms), §2 (Path A import) | doc + assets |
| Android permissions the field panel names | `android/.../ble/FieldReadinessReader.kt:30-41` | code |
| desk is live, heat feed is not | `docs/DEMO-STATUS.md` §1 | measured (older SHA) |
| 2.24 m / 2.7° / 0 false locks | **the lead's two-iPhone field run** — not in this tree | **[FIELD]** |
