# LOW-2 SAS prompts must be app-wide (`d8aae86b`)

**Symptom (human, two iPhones):** A scans B's QR. A shows the SAS sheet with the 6-digit code and
"Codes Match"; **B, the phone that was showing its QR, sees nothing.**

**Why it happened:** the responder prompt was presented by an `.alert` modifier attached twice to the
same state — once on the root `NavigationStack` of `MessagesView` and once inside `QRPairingSheet`. While
the QR sheet was open the root could not present over it, and the sheet's own copy was torn down with the
sheet. The engine was fine: B received `FRIEND_REQ` and A received `FRIEND_ACK`.

**Fix (merged in `main`):** one app-wide presenter, `PairingOverlayController` in
`ios/LinkUp/Views/PairingPromptOverlay.swift`.

- It attaches in `LinkUpApp` (`.onAppear` of the main `TabView`) and renders into a dedicated `UIWindow`
  at `windowLevel = .alert + 1`, so the card sits above every sheet, tab and alert on every screen.
- The presentation rules are pure and unit-tested in `ios/LinkUpTests/PairingPromptPresentationTests.swift`
  (`PairingPromptPolicy`): an unconfirmed responder prompt wins over an initiator session, and hiding a
  card is **never** a decline — only the Decline button or the engine's 60 s timeout ends a prompt.
- One alert per request: the haptic (foreground) or the local notification (background) is played from
  `AppState.responderPromptDidAppear`, never from the overlay.
- The overlay window's frame is set from `scene.coordinateSpace.bounds`; a window built with
  `init(windowScene:)` otherwise keeps a zero frame, which lays the card out into nothing and reproduces
  the "B sees nothing" symptom.

**Both phones must show the same code.** The 6-digit SAS is HKDF-SHA256 over
`token || ikA || ikB || xpkA || xpkB || nonceB` with the ordered `user_id` salt (`linkup-sas-v1`), 4 bytes
big-endian mod 1_000_000 — `V13Crypto.computeSasCode` on Android, `PairingCrypto.deriveSAS` on iOS, same
inputs in the same order. Both platforms test against the same vectors in `fixtures/ble-v1.3.json`:
`legitimate_a_b.sas_code = 247822`, `mitm_attacker_keys_same_token_and_nonce.sas_code = 635615`
(mitm differs from the legitimate pair). Android runs those vectors in
`android/app/src/test/java/org/linkup/app/protocol/Low2PairingV13Test.kt#sasVectorsMatchLegitimateAndDetectMitm`;
iOS in `ios/LinkUpTests/Low2PairingV13Tests.swift`.

**Still needs hardware:** the two-iPhone pass — B scans A's QR (or A scans B's), both phones show the same
6 digits, both tap "Codes Match", both get the friend entry, and the QR sheet being open on the responder
must not swallow the prompt. Nothing here can be verified on a Linux box: there is no Swift toolchain and
no iPhone.
