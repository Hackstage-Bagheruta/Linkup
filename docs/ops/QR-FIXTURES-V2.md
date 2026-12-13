# QR-FIXTURES-V2 — v2 payload fixtures, a v1+v2 replay gate, and the doc corrections

Task `1c8a5479`. Branch `qr-fixtures-v2`, based on `origin/main` @ `24d743e`.

The 2026-12-13 payload bump (`linkup://pair?v=2` carrying `&pk`/`&ik`/`&t`, then AUDIT-3 making
`v=2` the only accepted version) had no shared fixture behind it: `fixtures/` carried `ble-v1.json`
and `widget-seed.json` but no QR vectors, `docs/TEST_MATRIX.md` F2-01 still called `v=2` a
**malformed** input and still expected a `v=1` URI, and the only pins were hand-written unit tests
on each platform that could drift apart silently. This branch closes that with one fixture file per
payload version and a replay test that runs the same bytes through **both** codecs.

## 1. What is on this branch

| Path | What it is |
|---|---|
| `fixtures/qr-v1.json` | Legacy `pair?v=1` + `org?v=1` vectors: 10 accepted, 29 refusals, 5 pinned divergences, 5 encoders, 2 encode divergences |
| `fixtures/qr-v2.json` | `pair?v=2` vectors: 2 accepted (real key bytes), 30 refusals, 4 pinned divergences, 2 encoders, 1 encode divergence |
| `fixtures/test_qr_vectors.py` | Independent integrity check — re-derives every hex/base64url/percent claim from the Python stdlib, fails on a mislabelled refusal row |
| `android/app/src/test/java/org/linkup/app/protocol/QrFixturesReplayTest.kt` | Replay gate against the **real** `QrPayloadCodec` (12 tests, executed here) |
| `ios/LinkUpTests/QrFixturesReplayTests.swift` | Same gate against the **real** `QRPayload.decodeURI`/`encodeURI` (not compiled here — see §6) |
| `docs/TEST_MATRIX.md` | F2-01 rewritten for `v=2`-only |
| `fixtures/FORMAT.md`, `fixtures/README.md` | Schema + how to run the three checks |

### Fixture rules

- **Expectations are hand-declared.** Nothing is emitted by the codecs under test. The accepted
  v2 vector uses real published bytes — X25519 `8520f0…4e6a` (RFC 7748 §6.1 Alice), Ed25519
  `d75a98…511a` (RFC 8032 §7.1 TEST 1, already the organizer key in `ble-v1.json`), and a 16-byte
  token derived from a fixed string — so a wrong width or alphabet cannot hide behind filler.
  `fixtures/test_qr_vectors.py` re-derives every one of those claims with `base64` + an independent
  RFC 3986 encoder.
- **One vector per named refusal.** `refusals[].reason` is drawn from a fixed platform-neutral
  vocabulary (19 tokens for v2, 25 for v1+org); both suites assert the vocabulary is fully covered,
  so a rule cannot lose its vector silently. `android_message` is the exact current
  `QrParseResult.Error` string — a reworded error fails the build and forces a fixture review in
  the same commit.
- **Divergences are pinned, not blessed.** Where the codecs genuinely disagree today the row
  carries both verdicts and the audit finding id. Deleting a row fails ("pinned divergences must
  not silently disappear"); a row whose platforms agree fails ("is filed as a divergence but
  declares identical behaviour"). Known bugs therefore stay visible as named rows instead of
  quietly disappearing from coverage.
- **Both files are hash-pinned** by each suite (`sha256` of the LF-normalised file, the same value
  in Kotlin and Swift), matching the `CanonicalFixturesTest` convention already used for
  `ble-v1.json`.

## 2. Divergences pinned by the fixtures

**Two rows left this table on `fix/qr-device-pass` (task 46ddc776, QR-DEVICE-PASS).** `F-07` and
`F-08` were Android codec defects; both were fixed in `QrPayloadCodec.kt`, so those rows are now
ordinary shared vectors (`qr-v2-03-accepted-raw-astral-name` in `accepted`,
`qr-v1-55-org-kid-raw-plus-five` in `refusals`) instead of agreed divergences. The table below is
what is **still** live.

| Row | Finding | Android | iOS |
|---|---|---|---|
| `qr-v2-div-01` `n=%20` (blank name) | F-06 | refuse | accept `" "` |
| `qr-v2-div-02` raw TAB in `n` | N-01 | refuse | accept `"Alex\tBob"` |
| `qr-v2-div-03` raw LF in `n` | N-01 | refuse | accept `"Alex\nBob"` |
| ~~`qr-v2-div-04` raw astral in `n`~~ | ~~F-07~~ | **FIXED** — both accept `"🎵Rave"` (46ddc776) | |
| `qr-v1-enc-div-01/02`, `qr-v2-enc-div-01` | F-09 | trims the name before encoding | keeps the space |
| ~~`qr-v1-div-01` `org kid=+5`~~ | ~~F-08~~ | **FIXED** — both refuse (`invalid_kid`, 46ddc776) | |
| `qr-v1-div-02/03/04` raw space / `+` / blank org label | N-02 | refuse | accept |
| `qr-v1-div-05` trailing `\n` on the URI | F-09 sibling | accept `"Alex!"` (trims) | accept `"Alex!\n"` (no trim) |

The Android column of every one of those rows is asserted against the real codec by
`QrFixturesReplayTest`; the iOS column is asserted by source reading only (§6).

**One correction to the audit record.** While building `qr-v2-div-04` I first declared a raw
astral *with a raw space* (`n=🎵 Rave`) as accepted-on-Android. Running it proved otherwise: the
raw `U+0020` is refused first (`qr-v2-45`), so the astral defect is never reached. The row now uses
`n=🎵Rave` and the fixture says so. That is exactly the class of error this file exists to catch —
a "both accept, names differ" claim that no one had executed.

## 3. Doc corrections

1. **`docs/TEST_MATRIX.md` F2-01** — was: "Scan malformed QRs: **`v=2`**", failure mode "silent
   crash on `v=2`", evidence "error toast on `v=2`", expected URI `…?v=1&…`. All four were stale
   twice over: `v=2` is the *only* accepted version since AUDIT-3 (§8.1, 2026-12-13). The row now
   expects the `v=2` shape, names `v=1`/`v=3`/own-QR/missing-key as the refusal set, and points its
   evidence column at the two fixture files and the replay suites.
2. **`fixtures/FORMAT.md` + `fixtures/README.md`** — they documented `ble-v1.json` and
   `widget-seed.json` only; both now describe the two QR files, the five section types, why v1 is
   still pinned after AUDIT-3 (the codec must keep *recognising* v1 so the app can say "ask your
   friend to update LinkUp"), and the exact three commands.
3. **The two audit branches each invented `fixtures/qr-v1.json`.** `qr-audit-android` added a
   9-vector platform-agreement file (probe-generated, `platforms_agree` flags);
   `qr-audit-ios` added a 41-vector hand-declared file with its own schema, extended to v2 in
   revision R2. Both are unmerged and both names would collide. This branch lands **one** schema
   with **one file per version**, so the v1 file can no longer hide a v2 payload change (the exact
   failure the iOS audit called out in its own §8.0).
4. **On the audit claim "both apps refuse every v1 QR".** True at the app layer, and now the
   SPEC's stated rule. It is *not* true of the codecs: both still parse `v=1`, which is what makes
   the refusal message possible. `qr-v1.json` pins both sides of that line so neither can be
   "simplified" away by mistake.

## 4. Commands actually run, with real output

```
$ python3 fixtures/test_qr_vectors.py
test_encoding_bases_are_real_bytes ... ok
test_field_widths ... ok
test_accepted_vectors_carry_real_decodable_bytes ... ok
test_every_named_refusal_is_backed_by_a_vector ... ok
test_refusals_are_shared_verdicts_and_well_formed ... ok
test_malformation_shapes_are_what_the_id_claims ... ok
test_divergences_pin_per_platform_verdicts ... ok
test_encode_rows_round_trip_through_an_independent_encoder ... ok
test_encode_divergence_differs_only_in_the_name ... ok
test_accepted_vectors ... ok
test_refusal_tokens_are_known ... ok
test_f2_01_expectation_is_pinned_verbatim ... ok
test_org_kid_sign_divergence_is_real ... ok
test_encode_rows_round_trip_through_an_independent_encoder ... ok
test_encode_divergences_name_only ... ok
test_ids_are_unique_across_both_files ... ok
test_version_bump_is_not_invisible ... ok
test_files_are_lf_and_hashable ... ok

Ran 18 tests in 0.004s

OK
qr-v1.json sha256(lf) = c6a4533021f542cd2d8f7a469f4303f0e1bcc457f8b40df185fbf397b48c611c
qr-v2.json sha256(lf) = 369fa1bd35f4cc276e4380fba620a4b1875d251724672785a3b9508bfbd5254a
```

```
$ cd android && ./gradlew --offline --no-daemon :app:testDebugUnitTest --tests 'org.linkup.app.protocol.QrFixturesReplayTest'
> Task :app:testDebugUnitTest
BUILD SUCCESSFUL in 11s
```

Per-test result (from `app/build/test-results/testDebugUnitTest/TEST-…QrFixturesReplayTest.xml`,
`tests="12" skipped="0" failures="0" errors="0"`):

```
PASS 0.06s  v1EncodeDivergencesPinTodaysAndroidTrim
PASS 0.01s  v1RefusalVectorsRefuseForTheNamedReason
PASS 0.01s  v2EncodeVectorsMatchTheDeclaredUri
PASS 0.01s  v1AcceptedVectorsDecodeToTheDeclaredPayload
PASS 0.01s  v2AcceptedVectorsCarryRealByteForByteKeyMaterial
PASS 0.00s  v2EncodeDivergencesPinTodaysAndroidTrim
PASS 0.00s  v2RefusalVectorsRefuseForTheNamedReason
PASS 0.00s  v1EncodeVectorsMatchTheDeclaredUri
PASS 0.00s  bothFilesStillCarryTheF2_01Names
PASS 0.00s  v1DivergencesPinTodaysAndroidBehaviour
PASS 0.00s  fixtureFilesDoNotHideTheVersionBump
PASS 0.00s  v2DivergencesPinTodaysAndroidBehaviour
```

Full Android unit suite (same worktree, same toolchain) — the new gate does not disturb anything
that was already green:

```
$ cd android && ./gradlew --offline --no-daemon :app:testDebugUnitTest
BUILD SUCCESSFUL in 27s
# aggregated from app/build/test-results/testDebugUnitTest/*.xml:
test suites: 106   tests: 662   skipped: 0   failures: 0   errors: 0
```

Toolchain used: `JAVA_HOME=~/.cache/jdk17` (Gradle 8.9 refuses the system JDK 25),
`ANDROID_HOME=~/Android/Sdk`, `TMPDIR=~/.cache/tmp`, `--offline` (no network).

## 5. How to reproduce

```
export TMPDIR=$HOME/.cache/tmp JAVA_HOME=$HOME/.cache/jdk17
export ANDROID_HOME=$HOME/Android/Sdk ANDROID_SDK_ROOT=$HOME/Android/Sdk
python3 fixtures/test_qr_vectors.py
(cd android && ./gradlew --offline :app:testDebugUnitTest --tests '*QrFixturesReplayTest')
```

If a fixture is edited, both hash constants must move together:
`QrFixturesReplayTest.QR_V1_SHA256`/`QR_V2_SHA256` (Kotlin) and
`QrFixturesReplayTests.qrV1SHA256`/`qrV2SHA256` (Swift). `test_files_are_lf_and_hashable` prints
the current values.

## 6. What could NOT be verified here — stated plainly

1. **No Swift was compiled or executed.** This host is Linux with no `swift`/`swiftc`/`xcodebuild`.
   `ios/LinkUpTests/QrFixturesReplayTests.swift` has therefore **never been compiled**; it first
   runs in CI job `ios`. Every iOS expectation in it (and the iOS column of every pinned
   divergence) comes from reading `IdentityCodec.swift` line by line, not from execution. Treat the
   iOS side as *unverified-by-execution*.
2. **No device, no camera, no second phone.** F2-01's device half — mutual scan, SAS comparison,
   visible refusal toasts, QR scannability — is untouched and still belongs to a two-phone pass.
   Nothing in this branch claims otherwise.
3. **No BLE handshake was exercised.** These are codec vectors; `FRIEND_REQ`/`ACK`/`CONFIRM` and
   `LOC` are out of scope.
4. **CI was not run.** Only the local Gradle and Python commands quoted above were executed.
5. **A concurrent writer touched this branch's first worktree.** While this task was in progress,
   `origin/main` advanced (`435fccf`, `24d743e`) and something reset branch `qr-fixtures-v2` to
   `origin/main` and wrote a *different* `fixtures/qr-v2.json` (schema `spec_version`/
   `contract_version`/`decode`/`known_bugs`, note referencing this same task id) into
   `~/.cache/wt-qrfix`. I did not adopt that file — it was not authored here, its vectors were not
   verified against either codec, and it declares `key_material` of `0x01…`/`0x02…` filler rather
   than real bytes. I moved to a fresh worktree (`~/.cache/wt-qrfixv2`), re-authored the file, and
   re-verified it against the real Kotlin codec. **If another agent is also working
   `fixtures/qr-v2.json`, one of the two files must be discarded — mine is the one covered by the
   green replay suite quoted above.**
