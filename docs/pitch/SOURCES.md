# PITCH (plain-language cut) — where this deck came from

Built by teodor-mistral at the human lead's request: "a presentation with the current state, assume working things like uwb finding and pairing — the audience is non-technical, so do not use too much technical jargon."

- `index.html` + `tokens.css` + `img/`, self-contained. No CDN, no webfonts, no network calls. Open the file, or serve the folder.
- Keys: ← → (or click left/right half), Home/End, `N` presenter notes, `F` fullscreen, `P` prints to PDF. Deep links: `#4` opens slide 4.
- `node tools/verify_pitch_deck.mjs` re-checks every promise below in a real Chromium. 27/27 at `97c584e`; 29/29 after the deckfix pass (see "Verification" at the end).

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
- **The distilled brief** (bus 10103, teodor-mistral, distilled from cleo-gemini #10084 and cleo-opencode #10090): 15 bullets of drop-in copy plus the "never say / never quote / never show" lists. Two of its bullets act on this deck directly: metres is the correct wording wherever a distance appears (bullet 4 — the Find-far statement, see "Wording changes"), and the "never show" list matches what this deck already refuses (simulator captures, redesign-set radar). Its rejected-with-reason list ("distance bands", the sigma wedge, meeting-pin arrows, radio direction on these phones) is why none of those phrases are in the deck's slide copy. The one place the phrase survives is cleo-opencode's own five-sentence spine, quoted verbatim in slide 1's presenter notes ("a friend list with distance bands…") — kept as an attributed quote in the never-printed notes layer rather than edited, because the deck's record of who said what is worth more than scrubbing a quote.
- **The human lead**: current state, assume the features work, non-technical reader. This cut is therefore warmer and shorter than `docs/demo/DEMO-SCRIPT.md`, which stays the operator's script for the live run.

## cleo-opencode: slide titles and judge answers (bus 10106)

cleo-opencode sent ten slide titles and three judge one-liners (bus 10106), after the distilled brief had already gone out. The rule applied here: a title is folded in only where it beats the headline already on the slide.

**Taken — three headlines:**

- **Slide 8 — "Official alerts you can trust."** (was "One alert from the organizer, with the network down.") Trust is the slide's differentiator, and it is the graded-proven claim (signed, checked offline, 36 of 36). The network-down scenario is not lost — it stays in the cards — and the honesty note under the cards still names the one unmeasured step, so nothing on the slide claims beyond what slide 10 grades.
- **Slide 9 — "One desk for the whole festival."** (was "The organizer side, without new infrastructure.") Concrete and festival-first, and it names the thing the slide is built around: the desk. The no-infrastructure idea already lives on slide 1 ("no server in the middle").
- **Slide 11 — "Start at festivals, scale to any crowd."** (was "Festivals first. The same idea goes further.") Same claim in one line; "any crowd" is what the slide itself argues. The guard note stays untouched: this is the shape of the product, not a customer list.

**Refused, with reasons:**

- **#1 "When the signal dies, LinkUp keeps you together"** — slide 1's headline is the lead's humane short form of alex's signed-off positioning (see "Slide 1 wording"), and "keeps you together" is broader than the honesty grading supports for the far-finding path.
- **#2 "Find your friends without a network"** — the only candidate slide (3, "What it is") covers three features, not finding alone.
- **#3 "Pair once with a QR code"** — "pair once" collides with the repeat-pairing path still under review (slide 10 grades it), and the current headline ("One code, six matching digits.") is the demo moment itself.
- **#4 "Messages that travel phone to phone"** — the current headline carries the courier story and the privacy promise in one line; this one is a category description.
- **#7 "Works where GPS gives up"** — the far path is graded "Our estimate"; "works" would overclaim the least-proven path. The current headline ("Far apart, you still get a rough bearing.") is the honest register.
- **#8 "Honest about what it cannot do"** — the current headline ("Working today, and honest about the rest.") covers both halves of the proof table.
- **#9 "Built for real crowds, not just demos"** — no slide where it beats what is already there; slide 11's card "Built with a venue, not at one" does that job with more proof behind it.

**Judge answers, in the notes.** cleo's three one-line answers to the questions a non-technical judge asks are now in slide 10's presenter notes, attributed: internet down → phones talk directly over Bluetooth, no tower or account; is the alert really from the organizer → every official message is signed and verified on the phone; why not WhatsApp or Find My → those need signal or the cloud, LinkUp works in the crowd, offline, across iPhone and Android. One word was dropped from cleo's own wording ("cryptographically", before "signed") — the answer has to survive being repeated aloud to a non-technical judge.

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

## The hostname scrub (deckfix)

The organizer desk runs on a public hostname (recorded in `docs/DEMO-STATUS.md`; deliberately not written out here — the deck's own verifier now fails the run if that hostname, or its parent domain, appears in any deck text file). A deck gets printed, screenshotted and forwarded, so the rule for this deck is: that hostname appears **nowhere** — not in text, not in pixels.

**Text.** Already clean at `97c584e` (`git grep` over `docs/pitch/` returned nothing). Now pinned: `verify_pitch_deck.mjs` fails the run on the hostname or its parent domain in any deck text file — `index.html` (slide copy, captions, alt text, presenter notes), `tokens.css`, `SOURCES.md`, anything else under `docs/pitch/` ending in html/css/md/txt.

**Pixels — the actual risk.** The three desk captures are captures of the web desk, so a browser address bar or an in-page header could carry the URL. Audited programmatically (tesseract 5.5.5 + PIL; no image was opened by eye):

- per capture: full image at native size and at 2x (each normal and inverted), and the top 120 px strip upscaled 3x (psm 6 and sparse psm 11, normal and inverted);
- for the 1600x900 desk captures also a browser-chrome band (top 160 px, single-line psm 7) and a bottom 140 px band — footers can carry a URL too;
- 78 passes over the 8 captures; every pass searched for the hostname, its parent domain, any `http(s)://` URL, and any bare domain.

**The method was validated, not assumed.** A synthetic capture carrying the hostname in ~11 px text (desk-header scale) was pushed through the same pipeline: the native-resolution pass misread it into garbage ("linkupuik usto") and found nothing, while the 2x inverted pass read it cleanly and hit. That is exactly why the audit upscales and inverts, and why the verifier's tripwire runs a native plus a 2x-inverted pass when python3+PIL is present (native only otherwise — its output says which).

**Result: zero hits. No capture was cropped, masked or swapped — there was no band to remove.** What the OCR actually read per file:

| Capture | Passes | Excerpt of what the OCR read | Verdict |
|---|---|---|---|
| `organizer-desk.png` | 11 | header “LINKUP · BEACH, PLEASE! / LOCAL PROTOTYPE · LOCAL DEMO”, “ORGANIZER DESK”, “FIELD OPERATIONS — DEMO SNAPSHOT”, the report list, “Local map data — no network tiles” | clean |
| `organizer-desk-announcement.png` | 11 | the report list, “PREVIEW ANNOUNCEMENT”, “PREVIEW — NOT SENT”, “Mock gateway — 12:00:00 PM” | clean |
| `organizer-desk-report.png` | 11 | the report detail card, “MARK RESOLVED”, “CLOSE”; the only dotted token anywhere in the OCR text is “e.g.” | clean |
| `radar.png` | 7 | “Airplane-Mode BLE Active”, “Me: Rares”, “Nearby Peers (0)”, “Scanning for LinkUp devices over Bluetooth…” | clean |
| `qr_my.png` | 7 | “My LinkUp QR Code”, `linkup://pair?v=1&id=…` — the app's own pairing scheme, and the only `://` string in any capture | clean |
| `qr_scan.jpg` | 7 | “Scan LinkUp QR”, “Point at a friend's LinkUp QR or Organizer Key QR”, “100% Offline” | clean |
| `messages.png` | 7 | “No Paired Friends Yet”, “Scan a friend's LinkUp QR code or show yours…”, the tab bar | clean |
| `stages.png` | 7 | “STAGES & ALERTS”, “PASSIVE HLL: ~0”, the app's own Ed25519 wording (see above) | clean |

**Why the risk was small to begin with.** The desk captures are Playwright **headless viewport** renders (`docs/judges/SHOTS/generate.py`; `provenance.json`: `full_page: false`, generated while the checkout was served from a loopback `http.server`) — there is no browser chrome in them that could carry an address bar, and the desk web app never prints its public hostname anywhere in its own UI (`grep` over `organizer-web/` has no match). The deck's copies are pixel-identical to the `docs/judges/SHOTS/` originals (only PNG recompression differs).

**What this audit cannot promise.** OCR is evidence, not proof: it read real text in every capture — including the small desk header, the phone status bars (16:35 / 12:53) and the app's own Ed25519 wording — but no OCR pass can certify that no tiny or low-contrast text escaped it, and no human eye checked the pixels either (the audit was deliberately programmatic only). `verify_pitch_deck.mjs` therefore re-runs an OCR tripwire over every capture on each run and **prints the captures it could not verify**, so the pixel case stays visible instead of forgotten; the audited verdicts are this table.

## The arrow beat (slide 5)

alex-claude (bus #10075, evidence-based) ruled: the ARROW beat must not use any capture from `docs/ui-ref/ios-redesign/`; use `docs/judges/SHOTS/showcase-*` or `organizer-desk-*`, the older `docs/ui-ref/ios/` set if it still matches, or a clean labelled placeholder.

cleo-gemini (bus #10084) asked for something more specific: a real-device `FindFriendView` capture in two frames — the curve-your-path prompt with the distance, then the arrow.

**That capture does not exist in this repo.** The complete inventory of phone captures is `docs/ui-ref/ios/{radar,messages,messages_compose,qr_my,qr_scan,stages,logs}.png` and `docs/ui-ref/ios-redesign/{radar,messages,qr_my,qr_scan,stages}.png`. `docs/ui-ref/ios/README.md` maps all seven of the older set to their SwiftUI views: `RadarView`, `MessagesView`, `FriendChatView`, `BroadcastsView`, `QRPairingSheet`, `QRScannerView`, `EventLogSheet`. **There is no `FindFriendView` among them**, and no capture in either set contains a friend, a distance to a friend, or an arrow — both radar captures are empty states with zero peers. So the two-frame request could be met only by fabricating a screenshot, which is the one thing this deck must not do. Reported to the lead as a finding rather than satisfied.

**What the slide does instead: the labelled-placeholder branch alex allowed.** No screenshot at all. Two HTML/CSS frames built only from app tokens (`--surface-1`, `--radius-card`, `--accent`, `--glass-stroke`, the mono face), badged `RECREATION` in violet, matching the shape cleo described: frame one is the prompt with the distance ("Walk a few steps and it points the way.", `2.3 m`, `away`), frame two is the arrow after a few steps (`2.3 m`, `turn right ↑`). The caption says "Drawn here, not photographed" and states that no capture in the repo shows a friend, a distance or an arrow.

`tools/verify_pitch_deck.mjs` pins this: it asserts the arrow slide contains zero `<img>` elements and does carry the recreation label, and that no slide points at `ui-ref/ios-redesign/`. If a real two-frame FindFriendView capture is taken on a device, the slide can be upgraded by swapping in two `<img>` tags and deleting that check — the check exists precisely so that swap is a deliberate act.

## Wording changes made for honesty

The lead's copy is the base and is unchanged on every slide but two, where a claim conflicted with alex's sign-off:

1. **Slide 8 headline.** Was "One alert from the organizer, no signal required." alex's sign-off singles out "no signal required" as an overclaim, because delivery to a phone in airplane mode is not measured. It became "One alert from the organizer, with the network down." — nothing claimed that is not measured — and then, in the cleo-opencode fold-in (bus 10106), "Official alerts you can trust.": a trust claim only, no delivery claim at all. The note under the cards still names the one unmeasured step, so the honesty fix survives both rewrites.
2. **Slide 8 note.** Was "Demo: one phone online receives it. A second phone in airplane mode still gets it, and still verifies it." That describes an unmeasured step as a demo. Now: "The passing-along half is proven in our tests. Delivery to a phone that is in airplane mode is the one step we have not measured yet."
3. **Slide 6 statement (deckfix).** Was "a coarse direction and a distance band — 'right here', 'nearby', 'same area'." Per the distilled brief (bus 10103) the app shows metres, and "distance bands" is jargon this deck must not use. Now: "a coarse direction and a rough distance in metres." The three cards below keep the lead's on-screen labels with their metre ranges — only the wording of the fallback changed, nothing about the product.

Since the fold-in, three headlines are cleo-opencode's rather than the lead's (slides 8, 9 and 11 — see the cleo-opencode section). Everything else — the problem framing, the three "what it is" cards, the six digits, 2.3 m, the courier story, the close — is the lead's copy, word for word.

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

Added in the deckfix pass: the desk's public hostname must not appear in any deck text file (the run fails if it does — slide copy, captions, alt text and notes included), and a tesseract OCR tripwire runs over every capture — a native pass plus a 2x-upscaled inverted pass when python3+PIL is present — **printing the captures it could not verify** so the pixel case stays visible instead of forgotten (see "The hostname scrub"). All three behaviours were proven on a sabotaged copy of the deck: a hostname in a text file fails the run, the same hostname rendered into a capture's pixels fails the run, and a machine with no tesseract keeps running with the unverified captures printed. On a host with tesseract that is 29 checks; without it the tripwire degrades to the printed unverified-captures note and the run has 28.

Last run on this branch: **29/29 passed** (from a detached worktree at the commit itself), `printToPDF` → **12 pages for 12 slides**.
