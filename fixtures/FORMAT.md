# LinkUp shared fixtures

Both mobile clients consume the same `ble-v1.json` bytes. Each frame has a
receiver clock, a starting dedup set, and an expected processing outcome.
Chunk transfers list complete writes in transmission order. Organizer key
material is public RFC 8032 test data for fixtures only.

Run `python3 fixtures/generate.py --check` to re-encode and compare the fixture
file with the BLE-SPEC reference. Run `python3 fixtures/test_vectors.py` to
check chunk reconstruction, expiry boundaries, and duplicate handling.
`widget-seed.json` contains fictional stage data for the attendee widget.

## QR payloads: `qr-v1.json` and `qr-v2.json` (§8)

One file per payload version, five sections each, hand-declared expectations.

```
accepted[]            uri + expected payload (fields and byte widths)
refusals[]            uri + reason (platform-neutral token) + android_message + ios_error
divergences[]         uri + per-platform verdict + finding id   (the platforms DISAGREE today)
encode[]              inputs + expected_uri                     (both platforms agree)
encode_divergences[]  inputs + android_expected_uri + ios_expected_uri
```

- `qr-v1.json` — `linkup://pair?v=1` and `linkup://org?v=1`. Since AUDIT-3 (`docs/SPEC.md` §8.1)
  the apps accept `v=2` only, so these vectors pin the **codec** contract that makes the app-level
  refusal possible: the parser must still recognise a v1 URI (so the user sees "ask your friend to
  update LinkUp", not "malformed scan"). The app-layer rule itself is covered by
  `QrScanPolicyTest` (Android) and `AppState.handleScannedQRURI` (iOS), not here.
- `qr-v2.json` — `linkup://pair?v=2`. `accepted[0]` carries **real** key bytes (RFC 7748 Alice
  X25519, RFC 8032 TEST 1 Ed25519 public keys, a 16-byte token derived from a fixed string), so a
  wrong length or a wrong alphabet cannot hide behind filler. `refusals[]` has one row per named
  rule: envelope (`missing_version`, `unsupported_version`, `unknown_host`, `missing_query`,
  `malformed_query`), identity (`missing_id`, `invalid_id`, `reserved_id`), display name
  (`missing_name`, `name_raw_plus_or_whitespace`, `name_bad_percent_escape`,
  `name_invalid_utf8`, `name_too_long`) and key material (`missing_pk`, `invalid_pk` — including
  padded and non-canonical base64url — `missing_ik`, `invalid_ik`, `missing_token`,
  `invalid_token`).
- `divergences[]`/`encode_divergences[]` are **pins, not blessings**: each carries the audit
  finding id (F-06, F-07, F-08, F-09, N-01, N-02 in `docs/ops/QR-PAIRING-AUDIT-*.md`) and the
  behaviour of each platform *today*. A fix must update both codecs and the row together.
- Both files are hash-pinned by both replay suites (`sha256` of the LF-normalised file), so a
  vector edited for one platform alone goes red on the other.

Verification:

```
python3 fixtures/test_qr_vectors.py                                     # re-derives every byte claim
(cd android && ./gradlew :app:testDebugUnitTest --tests '*QrFixturesReplayTest')   # real Kotlin codec
# iOS: xcodebuild test -only-testing:LinkUpTests/QrFixturesReplayTests (also the `ios` CI job)
```

See `docs/ops/QR-FIXTURES-V2.md` for what is pinned, what is deliberately still broken, and what
could not be verified.
