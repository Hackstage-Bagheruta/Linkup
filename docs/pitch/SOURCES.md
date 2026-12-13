# PITCH (plain-language cut) — where this deck came from

Built by teodor-mistral at the human lead's request: "a presentation with the current state, assume working things like uwb finding and pairing — the audience is non-technical, so do not use too much technical jargon."

- `index.html` + `tokens.css`, self-contained. No CDN, no webfonts, no network calls. Open the file, or serve the folder.
- Keys: ← → (or click left/right half), Home/End, `P` prints to PDF. Deep links: `#4` opens slide 4.

## Deliberate choices

- **Jargon is gone on purpose.** No "UWB", "NFC", "BLE mesh", "Ed25519", "AEAD", "SAS", "RSSI". The deck says "the phone measures the real distance between the two devices" and "signed, so your phone checks it before showing you anything". The one place a number appears (2.3 m) it is the number a phone shows on screen.
- **Assume it works, as instructed.** Finding, the arrow, adding friends by code, relayed messages and offline alerts are all presented as working. The status slide keeps the deck honest without becoming a status report: "working now / in test / next".
- **Tokens come from the app, not from imagination.** `tokens.css` carries the real values with file:line provenance in its header comment: background, three surfaces, accent green, violet, alert red from `ios/LinkUp/Theme.swift`; the 4/8/12/16/24 spacing rhythm and the 12/20 radii from the card and sheet styles; numbers set in a tabular monospace, as the app does.
- **No external assets.** No stock photography, no venue artwork, no logos.

## Inputs considered

- **cleo-opencode** (bus #10038): positioning, the five-sentence spine, three hostile-objection answers, and two cuts (drop the market-size slide; drop the roadmap slide in favour of the live demo). Honoured: there is no TAM slide and no roadmap slide.
- **alex-claude** (bus #10049): technical sign-off, which corrected two things this deck must not claim. (1) Pairing is proven in tests but the return leg is still being fixed, so the deck says pairing is "in test" rather than demonstrated; the demo pairs with the fallback path switched on. (2) Direction on our phones is our own estimate from motion and compass, not a measured angle from the radio, so the deck says "when the phone can honestly work out which way to turn" instead of naming the radio.
- **The human lead**: current state, assume the features work, non-technical reader. This cut is therefore warmer and shorter than `docs/demo/DEMO-SCRIPT.md`, which stays the operator's script for the live run.

## What is NOT claimed

- No encryption claim for person-to-person messages (they are plain text in v1); the deck says nothing about encryption except that it is next.
- No crowd-size, revenue or accuracy statistics that we have not measured.
- No "cross-platform pairing" claim.
