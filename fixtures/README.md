# LinkUp shared fixtures

Both mobile clients consume the same `ble-v1.json` bytes. Each frame has a
receiver clock, a starting dedup set, and an expected processing outcome.
Chunk transfers list complete writes in transmission order. Organizer key
material is public RFC 8032 test data for fixtures only.

Run `python3 fixtures/generate.py --check` to re-encode and compare the fixture
file with the BLE-SPEC reference. Run `python3 fixtures/test_vectors.py` to
check chunk reconstruction, expiry boundaries, and duplicate handling.
`widget-seed.json` contains fictional stage data for the attendee widget.

## QR payloads (`qr-v1.json`, `qr-v2.json`)

The QR fixtures are the cross-platform contract for `docs/SPEC.md` §8: **one file per payload
version**, so a version bump cannot change the pairing URI without a fixture changing with it.

| File | Covers | Shape |
|---|---|---|
| `qr-v1.json` | `linkup://pair?v=1` (legacy, codec-level only) and `linkup://org?v=1` | `accepted`, `refusals`, `divergences`, `encode`, `encode_divergences` |
| `qr-v2.json` | `linkup://pair?v=2` (`&pk`, `&ik`, `&t`) | same five sections |

Rules that make these files a gate rather than decoration:

- **Expectations are hand-declared**, never emitted by the codecs under test. `qr-v2.json` carries
  one accepted vector whose `pk`/`ik`/`t` are real published key bytes (RFC 7748 Alice/Bob,
  RFC 8032 TEST 1) so a length or alphabet mistake cannot hide behind filler.
- **One vector per named refusal rule** (`refusals[].reason`, from a fixed platform-neutral
  vocabulary). A missing token means an unpinned rule; both replay suites assert the vocabulary.
- **Divergences are pinned, not blessed.** Where the two codecs genuinely disagree today
  (F-06/F-07/F-08/F-09/N-01/N-02 in `docs/ops/QR-PAIRING-AUDIT-*.md`) the row carries a
  per-platform verdict and a `finding` id, so the bug is visible and deleting the row fails the
  suite.
- **Both files are hash-pinned** by each replay suite (`sha256` of the LF-normalised file), so an
  edit for one platform alone goes red on the other.

Verification (all three run independently; only the first two execute on a Linux host):

```
python3 fixtures/test_qr_vectors.py
(cd android && ./gradlew :app:testDebugUnitTest --tests '*QrFixturesReplayTest')
# iOS: xcodebuild test ... -only-testing:LinkUpTests/QrFixturesReplayTests   (also the `ios` CI job)
```

`docs/ops/QR-FIXTURES-V2.md` records what is pinned, what is deliberately still broken, and what
could not be verified on this branch.
