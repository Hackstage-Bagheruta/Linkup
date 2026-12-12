# LinkUp shared fixtures

Both mobile clients consume the same `ble-v1.json` bytes. Each frame has a
receiver clock, a starting dedup set, and an expected processing outcome.
Chunk transfers list complete writes in transmission order. Organizer key
material is public RFC 8032 test data for fixtures only.

Run `python3 fixtures/generate.py --check` to re-encode and compare the fixture
file with the BLE-SPEC reference. Run `python3 fixtures/test_vectors.py` to
check chunk reconstruction, expiry boundaries, and duplicate handling.
`widget-seed.json` contains fictional stage data for the attendee widget.
