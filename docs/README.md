# LinkUp Documentation

Index of frozen protocol, verification, and demo documents:

- [`SPEC.md`](SPEC.md) — **BLE-SPEC v1.2** frozen wire contract: GATT UUIDs, ATT chunking (`W = min(mtu - 3, 512)` on Android / `.withoutResponse` on iOS), 1–2 hop store-and-forward relay + Hop Trace, dedup/TTL, Ed25519 signed organizer broadcasts, and QR pairing URI format.
- [`spec_examples.py`](spec_examples.py) — Reference Python 3 encoder verifying all `SPEC.md` §9 hex blocks and RFC 8032 Ed25519 vector 1 (`python3 docs/spec_examples.py`).
- [`TEST_MATRIX.md`](TEST_MATRIX.md) — Gate 1 (automated protocol, canonical fixture, and `core/signal/` checks) and Gate 2 (physical 3-phone Airplane-Mode Android ↔ iOS interop matrix).
- [`DEMO.md`](DEMO.md) — Timed `<= 3:00` 3-phone Airplane-Mode stage demo script, preloaded organizer key checklist, and RF fallback plan.
- [`ops/UPLINK-API.md`](ops/UPLINK-API.md) — **v1, frozen** hosted uplink contract: canonical host `https://linkup.zuik.us.to`, endpoint table (`/health`, `/crowd`, `/heatmap`, `/organizer`, `/loc/{mailbox}`), DTOs, signature preimage, error codes, auth, TTL/rate/retention numbers, privacy invariants, and client/offline policy.
- [`ops/DEPLOY.md`](ops/DEPLOY.md) — Operator summary for installing the uplink backend (`deploy/uplink/RUNBOOK.md`); states that the Proxmox install is an operator action and that deployment does not enable sync in the apps.
- [`ops/PERMISSION-PARITY.md`](ops/PERMISSION-PARITY.md) — **acceptance evidence table** for permission/onboarding (task `11a6cd45`): 16 rows (Bluetooth, Camera, Location when-in-use, Notifications × granted / denied / restricted-or-permanently-denied / not-yet-asked) with the expected iOS + Android outcome, the shipped copy, the Settings path and an EVIDENCE column for `feat/perm-onboarding-ios` / `feat/perm-onboarding-android`.
