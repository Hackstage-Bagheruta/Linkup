# ANNOUNCE-KEY: making the desk trusted by a phone

Status: **implemented on `feat/announce-key-trust`** (task 06ca72e1 follow-up), and §4b adds Path **D**, the
server-served key ring (`GET /org/v1/keys`, contract in `docs/ops/ORGANIZER-PLATFORM.md` §6.4). Read this before
the announcement demo. It is four short sections, one new path, and a table of what is still unfixed.

## 1. The problem, in bytes

The desk signs every announcement / stage update / RESOLVE / HEATMAP frame with `ORG_SIGNING_SEED_HEX`
(`server/org/announce.mjs` `signBcast`, `core/reports` `buildResolveFrame`). A phone accepts a frame only
if **all three** of these hold (SPEC §7.1, `ios/LinkUp/Protocol/OrganizerKeyStore.swift`
`verify(frame:)`, `android/.../protocol/OrgKeyStore.kt` `verifyBroadcast`):

1. `payload[0] = key_id` is 1..8 **and that id exists in the phone's own organizer table**;
2. `src_id` (header bytes 20..28) `== SHA-256(pk)[0..8]` for the key at that id;
3. the 64-byte Ed25519 signature over `header(hops=0) || payload` verifies under that `pk`.

So the phone needs exactly one thing the desk never sends it: **the desk's public key** (`kid` + `pk`).
It cannot be derived from the frames. Today no shipping build has it:

| Where a key could come from | Value on `origin/main` |
|---|---|
| `android/app/src/main/assets/org_keys.json` | `[]` |
| `ios/LinkUp/Resources/org_keys.json` | `[]` |
| `android/app/src/debug/assets/org_keys.json` | demo key 1 `d75a9801…` (**debug only**) |
| iOS `#if DEBUG` fallback (`OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex`) | same demo key (**debug only**) |
| The live desk | its own random seed — `deploy/org/install.sh` does `openssl rand -hex 32` |
| `GET /org/v1/keys` (Path D, below) | the live desk's **public** key, unauthenticated + cacheable — **served since ORG-KEYS**; no app fetches it yet |

The live desk's frames carry `key_id 1` with `src_id 332fdabfc91856f6`, while the demo key 1 has
`src_id 21fe31dfa154a261`. They are **not the same key**, so a debug phone that preloads the demo key
does not merely fail the signature — it fails at step 2 (`src_id`), which is the honest rejection but
also the reason nothing appears on screen. `fixtures/org/desk_frame.debug.json` records both numbers.

Nothing here weakens release. Keep the two `[]` files exactly as they are: "a shipped app trusts no
organizer until the attendee confirms one" is the security property, and CI now fails if a key lands
in a shipping source set.

## 2. Path A — trust the desk at runtime (fewest field steps: one paste, no rebuild)

Works on the build that is already installed. This is the path to use for the demo.

**On the desk host** (root, one command — prints everything, never prints the seed):

```bash
cd /opt/linkup-org/current
node tools/org/desk_org_uri.mjs --env-file /etc/linkup-org/org.env --label "Nibiru desk"
```

It prints `key_id`, `pk`, `src_id`, and one line like

```
linkup://org?v=1&kid=1&pk=<64 hex>&l=Nibiru%20desk
```

(`--json` for machine-readable; `--pk-hex …` if you only have the public half, e.g. the
`signer: key_id 1 pk <hex>` line `deploy/org/install.sh` prints on install.)

**On the phone** (seconds):

1. Android: Organizer/import card → **Paste** → the URI → **Import** → the dialog shows the label and
   the key fingerprint (first 8 hex of `pk`) → **Add**.
   iOS: QR screen → **Paste link** → the same URI → confirm the same dialog.
2. The dialog may say **Replace**: the desk uses `key_id 1` and so does the bundled demo key, so
   confirming swaps the demo key for the real desk key *on that phone*. That is the intended trust
   decision; the fingerprint in the dialog is what the operator must check.
3. Confirm the table: the organizer list now shows the desk with `src_id` **332fdabf…** (or whatever
   `desk_org_uri.mjs` printed). A desk frame then renders; a desk frame with one flipped byte does not.

Both platforms persist a confirmed import and restore it at launch
(Android `files/orgkeys/imported_v1.json` via `restoreImported()`, iOS
`UserDefaults linkup.scannedOrgKeys.v1` via `restoreScannedOrganizerKeys`), so this survives a restart
but not an uninstall.

**Cost of Path A on one handset:** that phone no longer trusts the *demo* key at `key_id 1`, so it stops
verifying phone-originated "Organizer Mode" broadcasts signed with the demo seed. If both demos must run
on one handset, use Path B with a desk key_id of 2..8, or import the desk key on a second handset.

## 3. Path B — bundle the desk key in a DEBUG build (no field steps, needs a rebuild)

One checked-in file is the single source of truth, including provenance:

```bash
# 1. put the desk public key + where it came from into the fixture
$EDITOR fixtures/org/desk_key.debug.json     # desk.key_id (2..8), desk.pk_hex, desk.label, desk.source, desk.captured_at

# 2. regenerate both debug artifacts (android debug asset + the iOS #if DEBUG source)
node tools/org/debug_trust_anchor.mjs

# 3. prove nothing drifted / nothing leaked
node tools/org/debug_trust_anchor.mjs --check
node --test tools/org/org_trust_anchor.test.mjs
```

Writes exactly two files, both debug-only:
`android/app/src/debug/assets/org_keys.json` and `ios/LinkUp/Protocol/DeskTrustAnchor.generated.swift`
(everything inside `#if DEBUG`, consumed by `OrganizerKeyStore.loadBundled`).

The generator **refuses** `key_id 1`: that slot is the bundled demo key, and a file must not silently
take it away from the phone-to-phone demo — a desk that really signs with `key_id 1` is Path A's job.
It also refuses a `src_id` that does not match the key, a missing label, and a missing `source` field.

Why Path A is the recommendation for this demo: the live desk's key is generated on the host and is not
in the repo, so Path B cannot be pre-filled for it — it costs a rebuild, a reinstall on every handset,
and the same "read the key off the host" step first. Path A costs one paste on each handset, works on the
builds already installed, and does not need a Mac.

## 4. Path C — the no-phone-change alternative, and what it costs

Reseed the **dev** deploy with the RFC 8032 demo key so that any build which already bundles demo key 1
verifies desk frames with no import at all:

```bash
# on the dev host, once. --seed-file keeps the secret out of shell history.
printf '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60' > /root/desk-demo-seed.hex
sudo deploy/org/install.sh --rotate-key --seed-file /root/desk-demo-seed.hex
```

**What it does not fix:** release builds still ship `[]`, so they verify nothing. This makes *debug*
builds work (and only because they preload demo key 1). It is not a substitute for Path A/B on a
release build.

**What it weakens — read before doing it:** that seed is printed in this repository, in
`fixtures/ble-v1.json`, and in `ReleaseOrganizerKeyTest.kt`. Once the desk signs with it, **anyone who
can reach the desk's BLE radio or the desk API can forge announcements, stage updates, RESOLVE frames
and heatmaps that every debug build accepts as official.** Acceptable on a throwaway dev deploy;
never on a desk real attendees point a phone at.

**Blast radius, quantified (from the code, not guessed):**

| Thing | Signed by | Survives a reseed? |
|---|---|---|
| Reports (`kind 0x03`) and votes (`0x04`) | the **installing phone's** key, `key_id 0x00`, self-signed | **Yes** — no report or vote becomes invalid; the org seed is not involved |
| `reports.resolution_frame` (RESOLVE `0x05`) | the org key | **No** — every already-stored RESOLVE frame stops verifying, so a pin that was resolved can show as open again |
| `announcements.frame_hex` (already published rows) | the org key | **No** — but they also carry `ttl_sec` 1800, so anything older than 30 min is dropped for expiry anyway |
| HEATMAP (`0x06`) | re-signed by the desk with the *current* key on each `/org/v1/heat` response | **Yes** — the next poll is signed with the new key |
| A phone that already imported the **old** desk key | — | **No** — `src_id` no longer matches, so all desk frames are dropped until the new key is imported (Path A again) |

Cheaper middle option if the only goal is avoiding the `key_id 1` collision: keep the secret and change
only its slot, `ORG_SIGNING_KEY_ID=2` in `/etc/linkup-org/org.env` + restart. Same blast radius rows as
above, no public seed, and it composes with Path B (the generator wants 2..8).

## 4b. Path D — let the phone FETCH the public key (no paste, no rebuild, no seed on the phone)

**Server half: done.** `GET /org/v1/keys` (contract: `docs/ops/ORGANIZER-PLATFORM.md` §6.4) serves the desk's
organizer **public** key ring:

```bash
curl -s https://<desk-host>/org/v1/keys | python3 -m json.tool
{
  "keys": [{"key_id": 1, "pk_hex": "fc7eba49…", "src_id": "332fdabfc91856f6",
            "created_ts": 1797100000, "status": "active"}],
  "authoritative_key_ids": [1],
  "precedence": "server_wins",
  "collisions": [{"key_id": 1, "conflicts_with": "debug_bundled_demo_key",
                  "bundled_src_id": "21fe31dfa154a261", "served_src_id": "332fdabfc91856f6",
                  "resolution": "server_wins"}],
  "server_time": 1797100000
}
```

Only public material is in there — no seed, no private field, and the response edge refuses a field named like a
secret. Retired slots are served too (`status: "retired"`), so a rotation does not invalidate frames that were
already signed; the ledger lives in the `org_keys` table, so it survives a restart, and `ORG_RETIRED_KEYS` imports
an old public half whose seed this host never held. The route is **unauthenticated on purpose** and cacheable
(`public, max-age=300, must-revalidate` + `ETag`); §6.4 of the contract states what a hostile TLS termination gains
(it can substitute a key and forge with it — never the private half) and the operator fingerprint check that bounds
it.

**`key_id 1` is the one trap.** The live desk signs with `key_id 1`, which is also the slot DEBUG builds bundle the
RFC 8032 demo key into. The response resolves it explicitly rather than leaving two hex strings to be compared:
`authoritative_key_ids` says which ids the server speaks for, `precedence: "server_wins"` says the fetched key
replaces a bundled/imported one with the same id, and `collisions[]` names the exact bundled key being superseded
(empty when the desk really signs with the demo seed — e.g. Path C — because then id 1 *is* the demo key). A build
that keeps the demo key at id 1 does not fail silently: the desk frame is dropped on `src_id`.

**Device half: NOT DONE — this is what remains.** Neither app fetches the endpoint yet
(`android/app/src/main/assets/org_keys.json` and `ios/LinkUp/Resources/org_keys.json` are still `[]`, and must stay
`[]` — a fetched key is a **runtime** trust decision, not bundled material, so `tools/release_leak_sweep.py` keeps
passing). The client work, per §6.4 and identical on both platforms:

1. `GET /org/v1/keys` over HTTPS on start and on the announcement-poll cadence (≤ 300 s staleness otherwise).
2. Merge into the **existing runtime** trust table (`OrgKeyStore` / `OrganizerKeyStore`), keyed by `key_id`, applying
   `authoritative_key_ids` + `precedence` — i.e. a fetched key replaces a bundled/imported one with the same id.
3. Show the operator the adopted `src_id`; that fingerprint is the only defence against a hostile TLS termination.
4. Keep the offline-first behaviour: a failed fetch changes nothing, and a phone holding no key still reports
   `unknown_key` rather than a fake "verified".

Cost of Path D once the client lands: zero field steps and zero rebuilds per handset — the desk key is whatever the
desk serves on the day. Until then, **use Path A for the demo**; do not claim the apps can fetch this yet.

## 5. What CI enforces from now on

| Gate | Proves |
|---|---|
| `node --test tools/org/org_trust_anchor.test.mjs` | the real 51-byte capture is a **truncated 183-byte frame** and never verifies; a complete frame of the same geometry verifies under a key that knows the desk and fails under the demo key (`src_id`) and with one flipped byte; no organizer key reaches `android/app/src/main`, `android/app/src/release` or `ios/LinkUp/Resources`; the generated artifacts match the fixture; the generator refuses `key_id 1`, a wrong `src_id`, and missing provenance |
| `android/app/src/test/java/org/linkup/app/ReleaseTrustAnchorTest.kt` | the same release invariant from inside the Android build (planting a key in `src/main` fails it) |
| `android/app/src/test/java/org/linkup/app/DeskTrustAnchorTest.kt` | the Kotlin receive path: `FrameCodec.decode` + `OrgKeyStore.verifyBroadcast` accept the 183 B frame, reject a flipped byte (`BAD_SIGNATURE`), reject a demo-key-only case (`ORGANIZER_SOURCE`), reject the truncated capture (`LENGTH_MISMATCH`) |
| `ios/LinkUpTests/DeskTrustAnchorTests.swift` | the same six assertions through `LinkUpFrame.decode` + `OrganizerKeyStore.verify` |
| `node --test server/org/server.test.mjs` (`ORG-KEYS …`) | the served ring is public-only (the seed never appears, no secret-shaped field, no seed column), `key_id`/`pk_hex`/`src_id` agree, a real desk frame verifies against **only** the fetched keys (and a flipped byte does not), a rotated key stays served and still verifies a pre-rotation frame, `ORG_RETIRED_KEYS` verifies a key whose seed the host never held, and a response cannot be misread as "key_id 1 is the demo key" |
| `node --test server/org/conformance.test.mjs` (`keys:` step) | the same contract measured independently: `src_id` recomputed from `core/reports`, the frame verified with the harness's own verifier, cache headers cacheable-not-`no-store`, `authoritative_key_ids`/`precedence`/`collisions` consistent, `405 + Allow` on a write |

## 6. Still needs a Mac or a device

- `xcodegen` + `xcodebuild` and a real XCTest run: `DeskTrustAnchorTests.swift` is written and
  parse/typecheck-clean on Linux (`swiftc -parse`, and `-D DEBUG -typecheck` for the generated anchor),
  but CryptoKit/UIKit do not exist here, so it has never **executed**. Treat it as unrun until someone
  with Xcode runs it.
- The Path A paste on a real handset, camera-less (paste path) and via QR, plus one restart to confirm
  the import persisted.
- **Path D's device half** (§4b): `GET /org/v1/keys` fetch + merge on both platforms, the `src_id` fingerprint in
  the UI, and the offline behaviour when the fetch fails. The server has served the endpoint and CI covers it; no
  shipping build calls it, so "the phone fetches the key" is **not** true yet — say "the server serves it".
- Deriving the live desk's `pk`: needs root on the desk host. Nothing in this branch was deployed,
  and CT118/CT120 were not touched.

## 7. When the announcement beats the key (ANNOUNCE-PENDING-KEYS, Android)

A supervisor frame can reach a phone **before** that phone has the key for it — the phone that just walked
into range of a friend. Until `feat/announce-pending-keys-android` the Android engine answered
`drop:unknown_key` and the frame was gone: no row, no notification, no error anywhere.

The rule now (mirroring `ios/LinkUp/Protocol/OrganizerFrameKeyWaitlist.swift` and the `pending` outcome of
`core/announce/ingest.mjs`):

- An **ALERT / STAGE_UPDATE** BCAST whose only defect is a `key_id` this phone cannot resolve is **parked**
  in `PendingAnnouncementWaitlist` (RAM only). It is not displayed, not notified, not relayed, not inserted
  into the dedup set, and it cannot spend hop budget.
- It is **re-verified by the ordinary receive path** — same codec, same key table, same expiry/skew rules,
  same dedup set — the moment a key for that id exists, whether it arrives by QR/paste import
  (`OrgKeyStore.addOrReplace`) or by any other table that calls `OrgKeyStore.notifyKeyArrived`.
- Bounded twice: at most `PendingAnnouncementWaitlist.DEFAULT_CAP` (32) frames, oldest wait evicted first,
  and no frame waits longer than `DEFAULT_MAX_AGE_SEC` (300 s, the shared clock-skew window) or past its own
  `expires_at`. A stale wait is **refused, never resurrected**.
- One wait per `msg_id`: the same announcement fetched over HTTP and relayed over BLE is one parked frame and
  one display.
- Bounded rejection of everything else: `key_id 0` (self-signed marker, §7.1), HEATMAP (its own 60 s
  applicability window and its own HTTP pull) and any bad signature / wrong `src_id` stay **final drops**.

The engine's return value for a parked frame is deliberately still `drop:unknown_key`: that is the canonical
verdict in the shared `fixtures/ble-v1.json` vector `unknown_key`, and iOS keeps the same verdict with its
waitlist one layer above. Parking is observable through `RelayEngine.pendingAnnouncementCount()`,
`pendingAnnouncementFrames()`, `reverifyPendingAnnouncements()` and the diagnostic
`RelayEventListener.onAnnouncementHeld`. No wire change, no new opcode, no change to key precedence.

Not covered by unit tests: the actual handset behaviour on the festival floor. See §6 — the device run is
still the gap.
