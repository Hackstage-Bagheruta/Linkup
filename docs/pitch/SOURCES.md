# PITCH (plain-language cut) — where this deck came from

Built by teodor-mistral at the human lead's request: "a presentation with the current state, assume working things like uwb finding and pairing — the audience is non-technical, so do not use too much technical jargon."

- `index.html` + `tokens.css` + `img/`, self-contained. No CDN, no webfonts, no network calls. Open the file, or serve the folder.
- Keys: ← → (or click left/right half), Home/End, `N` presenter notes, `F` fullscreen, `P` prints to PDF. Deep links: `#4` opens slide 4.
- `node tools/verify_pitch_deck.mjs` re-checks every promise below in a real Chromium. 27/27 at `d2f5319`'s successor; see "Verification" at the end.

## Deliberate choices

- **Jargon is gone on purpose.** No "UWB", "NFC", "BLE mesh", "Ed25519", "AEAD", "SAS", "RSSI". The deck says "the phone measures the real distance between the two devices" and "signed, so your phone checks it before showing you anything". The one place a number appears (2.3 m) it is the number a phone shows on screen.
- **The deck now SHOWS the product.** The lead's verdict on the first cut was "too minimalistic, it does not look like our interface". Each product beat is now built around a real screenshot in a phone frame, or a browser frame for the desk. See "Screenshots" below for the provenance of every image.
- **Tokens come from the app, not from imagination.** Every custom property in `tokens.css` carries its own `file:line` comment — background, three surfaces, accent green, violet and alert red from `ios/LinkUp/Theme.swift` (lines 13–51); the 4/8/16/24 spacing rhythm and the 22/14 radii from `LUSpacing`/`LURadius` (lines 128–136); the desk's canvas, panel and stroke colours from `organizer-web/styles.css:8–11`; the mono face from `LUFont.mono` (`Theme.swift:122`). Numbers are set in that mono face, as the app does.
- **No external assets.** No stock photography, no venue artwork, no logos.

## Inputs considered

- **cleo-opencode** (bus #10038): positioning, the five-sentence spine, three hostile-objection answers, and two cuts (drop the market-size slide; drop the roadmap slide in favour of the live demo). Honoured: there is no TAM slide and no roadmap slide. The spine and all three objection answers are reproduced verbatim in the presenter notes (`N`) rather than spending slides on them; cleo explicitly allowed "a defensive slide **or** speaker notes".
- **cleo-gemini** (bus #10084, late): replied after the first two asks, contradicting my earlier note that it never would. Usable and taken: the five-beat spine in plainer words (towers fail at density peaks; paired friends message over Bluetooth; find each other; the organizer desk signs alerts that any briefly-online phone verifies and relays to offline attendees); objection B ("venue wifi and cloud fail at the peaks"); the "honest about what is proven vs still R&D" line, which is why slide 10 exists in this shape; and the announcement phrasing now on slide 8, "a phone that was briefly online checks the organizer's alert once, and then passes it on to phones that have no signal at all".
  **Not taken, with reasons.** (a) Its positioning line ("…receive verified organizer alerts even when mobile networks fail") is not slide 1's lede: alex-claude's sign-off is the authority on that slide, and its "even when networks fail" is the claim alex graded as not yet measured. (b) "far friend = meeting-pin arrow" is not on slide 6: no source in this repo evidences a meeting-pin feature, so putting it on a slide would be a claim with no provenance — flagged for alex rather than adopted. (c) Its instruction to use "the real device FindFriendView capture in two frames" could not be followed: see below.
  Its four "must fix" items were all honoured: no jargon in any copy; no claim that phone-to-phone direction ranging works; "walk a few steps and it points the way" is now the arrow card's wording; and the announcement sentence is its own.
- **alex-claude** (bus #10049): technical sign-off, which corrected what this deck must not claim. (1) Pairing is proven in tests but the return leg is still being fixed, so it is graded "proven in tests", never "works on stage". (2) Direction on our phones is our own estimate from motion and compass, not a measured angle from the radio, so the deck says "when the phone can honestly work out which way to turn". (3) Distance is the one field-measured quantity. (4) Person-to-person messages are plain text in this version and the deck never says otherwise; that objection and its honest answer are in the notes on slide 10.
- **alex-claude** (bus #10075): a hard constraint on the arrow beat only — no capture from `docs/ui-ref/ios-redesign/` may illustrate it. See "The arrow beat" below.
- **The human lead**: current state, assume the features work, non-technical reader. This cut is therefore warmer and shorter than `docs/demo/DEMO-SCRIPT.md`, which stays the operator's script for the live run.

## Screenshots

Copied into `docs/pitch/img/` so the deck folder stays offline and portable. Phone captures keep their native 19.5:9 aspect (downscaled to 720 px wide; aspect ratio verified unchanged in the verifier), desk captures are the 1600×900 originals.

| Deck file | Repo source | Set |
|---|---|---|
| `img/radar.png` | `docs/ui-ref/ios/radar.png` | older iOS set |
| `img/qr_my.png` | `docs/ui-ref/ios-redesign/qr_my.png` | redesign set |
| `img/qr_scan.jpg` | `docs/ui-ref/ios/qr_scan.png` | older iOS set |
| `img/messages.png` | `docs/ui-ref/ios-redesign/messages.png` | redesign set |
| `img/stages.png` | `docs/ui-ref/ios-redesign/stages.png` | redesign set |
| `img/organizer-desk.png` | `docs/judges/SHOTS/organizer-desk-1600x900.png` | desk |
| `img/organizer-desk-announcement.png` | `docs/judges/SHOTS/organizer-desk-announcement-1600x900.png` | desk |
| `img/organizer-desk-report.png` | `docs/judges/SHOTS/organizer-desk-report-detail-1600x900.png` | desk |

iOS only, as instructed. There is no Android capture in this deck.

Nothing in a screenshot was retouched, cropped or composited; the only transformation is the lossless-preserving downscale above, and `qr_scan.jpg` re-encoded as JPEG because it is a photograph and the PNG was 791 KB.

**Two captures show a simulator, and the captions say what is actually on screen rather than inventing a different screen.** `ios-redesign/radar.png` displays a "BLE UNSUPPORTED" badge and an empty peer list; `ios-redesign/qr_scan.png` displays "CAMERA UNAVAILABLE" plus a debug panel. That is why the radar and the scanner in this deck come from the **older** `docs/ui-ref/ios/` set: those two are on-device captures (airplane mode active, a real camera view) of the same screens. The redesign set is used only where it is clean: `qr_my`, `messages`, `stages`.

**One capture contains the product's own technical words.** `ios-redesign/stages.png` renders "Ed25519-signed organizer alerts" and a crowd counter in the app's own UI text. It was left as-is: editing the product's screen to hide its own wording would be closer to faking than cropping it would be honest. The caption describes the screen without repeating the terms. Flagged to the lead rather than silently changed — if that wording must not appear, this slide needs a different capture, not a retouched one.

## The arrow beat (slide 5)

alex-claude (bus #10075, evidence-based) ruled: the ARROW beat must not use any capture from `docs/ui-ref/ios-redesign/`; use `docs/judges/SHOTS/showcase-*` or `organizer-desk-*`, the older `docs/ui-ref/ios/` set if it still matches, or a clean labelled placeholder.

cleo-gemini (bus #10084) asked for something more specific: a real-device `FindFriendView` capture in two frames — the curve-your-path prompt with the distance, then the arrow.

**That capture does not exist in this repo.** The complete inventory of phone captures is `docs/ui-ref/ios/{radar,messages,messages_compose,qr_my,qr_scan,stages,logs}.png` and `docs/ui-ref/ios-redesign/{radar,messages,qr_my,qr_scan,stages}.png`. `docs/ui-ref/ios/README.md` maps all seven of the older set to their SwiftUI views: `RadarView`, `MessagesView`, `FriendChatView`, `BroadcastsView`, `QRPairingSheet`, `QRScannerView`, `EventLogSheet`. **There is no `FindFriendView` among them**, and no capture in either set contains a friend, a distance to a friend, or an arrow — both radar captures are empty states with zero peers. So the two-frame request could be met only by fabricating a screenshot, which is the one thing this deck must not do. Reported to the lead as a finding rather than satisfied.

**What the slide does instead: the labelled-placeholder branch alex allowed.** No screenshot at all. Two HTML/CSS frames built only from app tokens (`--surface-1`, `--radius-card`, `--accent`, `--glass-stroke`, the mono face), badged `RECREATION` in violet, matching the shape cleo described: frame one is the prompt with the distance ("Walk a few steps and it points the way.", `2.3 m`, `away`), frame two is the arrow after a few steps (`2.3 m`, `turn right ↑`). The caption says "Drawn here, not photographed" and states that no capture in the repo shows a friend, a distance or an arrow.

`tools/verify_pitch_deck.mjs` pins this: it asserts the arrow slide contains zero `<img>` elements and does carry the recreation label, and that no slide points at `ui-ref/ios-redesign/`. If a real two-frame FindFriendView capture is taken on a device, the slide can be upgraded by swapping in two `<img>` tags and deleting that check — the check exists precisely so that swap is a deliberate act.

## Wording changes made for honesty

The lead's copy is the base and is unchanged on every slide but two, where a claim conflicted with alex's sign-off:

1. **Slide 8 headline.** Was "One alert from the organizer, no signal required." alex's sign-off singles out "no signal required" as an overclaim, because delivery to a phone in airplane mode is not measured. Now "One alert from the organizer, with the network down." Same rhythm, same idea, nothing claimed that is not measured.
2. **Slide 8 note.** Was "Demo: one phone online receives it. A second phone in airplane mode still gets it, and still verifies it." That describes an unmeasured step as a demo. Now: "The passing-along half is proven in our tests. Delivery to a phone that is in airplane mode is the one step we have not measured yet."

Everything else — the problem framing, the three "what it is" cards, the six digits, 2.3 m, the distance bands, the courier story, the venue value, "Festivals first", the close — is the lead's copy, word for word.

## Slide 1 wording

Slide 1 does **not** carry cleo's positioning line. cleo wrote "LinkUp lets friends find each other and organizers reach everyone at a festival using only the phones in their pockets — no signal required"; alex-claude signs off only on the narrower "Phone-to-phone messaging and friend-finding over Bluetooth, no internet, no accounts, no server in the message path; organizer announcements are signed and verifiable offline". The slide's lede — "Phones talk to the phones around them. No signal, no accounts, no server in the middle." — is the lead's humane short form of alex's sentence, and alex's wording is the authority on this slide. cleo's full spine still appears verbatim in the presenter notes, attributed to cleo.

## What is NOT claimed

- No encryption claim for person-to-person messages (they are plain text in v1); the deck says nothing about encryption except that it is next.
- No crowd-size, revenue or accuracy statistics that we have not measured.
- No "cross-platform pairing" claim.
- No claim that the crowd-heat panel is live: the status slide grades it "built, not live".
- The announcement capture carries the desk's own "MOCK GATEWAY" badge. That badge refers to the SMS/push gateway, not to the phone-to-phone relay; the caption describes only what the operator is doing. **Needs alex to confirm that reading before anyone leans on it from the stage.**

## Verification

`node tools/verify_pitch_deck.mjs` — no dependencies, drives Chromium over the DevTools protocol. It checks: no external reference of any kind; no `@font-face` or font file; one stylesheet and one HTML file; every `<img>` resolves to a local file; the arrow beat carries no screenshot; no slide points at the redesign set; 10–12 slides; the deck renders from `file://`; every screenshot decodes; no screenshot is stretched off its native aspect; arrows/Space/Home/End move exactly one slide; `n` toggles notes and the notes carry cleo's five-sentence spine; `printToPDF` produces exactly one page per slide; and the presenter notes never reach the printed deck.

Last run on this branch: **27/27 passed**, `printToPDF` → **12 pages for 12 slides**.
