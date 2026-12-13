# ANNOUNCE-OFFLINE-RELAY — one phone has internet, everyone else still gets the announcement

**Task:** `7ae700aa` (P0). The promise: *a phone that fetches an announcement over the internet must be able to hand
it to phones with no internet, over our BLE relay, and it must still verify there.*
**Branch:** `feat/announce-offline-relay`. **Read with:** `ANNOUNCE-KEY-TRUST.md` (how a phone gets the desk key),
`ANNOUNCE-KEY-FETCH.md` (the HTTPS key fetch), `ANNOUNCE-PEER-RELAY.md` (why a relayed frame is verified, not
trusted).

---

## 1. The chain, and why it is the P0

At a festival exactly one phone has a usable connection at a time. The desk signs an announcement, that phone
fetches it, and every phone around it can only hear the desk's signature **because that phone re-broadcasts the
bytes it fetched**. Everything downstream is already signature-checked, so the interesting question is not "does
the receiver trust the relay" (it must not — see `ANNOUNCE-PEER-RELAY.md`) but "does the frame ever reach the
receiver's radio at all, and what does a phone with no key do with it?"

```
desk ──HTTPS──> phone A ──BLE──> phone B (airplane mode, never fetched anything) ──BLE──> phone C
                 fetch + verify        hold (no key) → re-verify on key import
```

## 2. The real path (file by file)

| step | core (reference) | Android | iOS |
|---|---|---|---|
| key fetch | — (modelled by the test) | `OrgKeysFetcher` (`deviceapi/OrgKeysFetcher.kt:221`) → `OrgKeyStore.trustFetched` (`ble/LinkUpBleService.kt:597`) | `OrganizerKeysClient` → `refreshOrganizerKeysIfDue` (`AppState.swift:2850`) |
| announcement fetch → frame bytes | `AnnouncementIngest.ingest(row.frame_hex, {path:'http', row})` (`core/announce/ingest.mjs:256`) | `pullAnnouncementFrames` → `handleIncomingFrame(HTTP_ANNOUNCEMENT_SOURCE, …)` (`ble/LinkUpBleService.kt:659`) | `applyAnnouncementRows` (`AppState.swift:2815`) → `handleIncomingRawFrame` |
| verify (§7.1) | `decodeFrame` (`core/reports/report.mjs`) | `OrgKeyStore.verifyBroadcast` | `OrganizerKeyStore.verify(frame:)` |
| **queue for re-broadcast** | `relayedFrameHex` (`core/announce/ingest.mjs:378`) | step 7 `canRelay` (`protocol/RelayEngine.kt:580`) → `withRelayHop` → `enqueueLocked` | step 7 `canRelay` (`Protocol/RelayEngine.swift:504`) → `enqueueOutbound` |
| radio receive | `ingest(frame, {path:'ble', peerId})` | `handleIncomingFrame` (`LinkUpBleService.kt:2899`) | `handleIncomingRawFrame` (`AppState.swift:2330`) |
| no key yet → **hold** | `INGEST_OUTCOME.PENDING` / `addOrgKey` | `PendingAnnouncementWaitlist` (`protocol/PendingAnnouncementWaitlist.kt:31`, wired at `RelayEngine.kt:494`) | `OrganizerFrameKeyWaitlist` (`Protocol/OrganizerFrameKeyWaitlist.swift:25`, wired at `AppState.swift:2357`) |
| key arrives → re-verify | `addOrgKey` → `reverified` + `relayed` | `onOrganizerKeyArrived` → `reverifyPendingLocked` (`RelayEngine.kt:674`, `:699`) | `reverifyHeldOrganizerFrames` (`AppState.swift:2379`) |
| display | `announcements()` | `getAnnouncementsSnapshot` | `organizerAlerts` |

The invariant that holds all the way down: **an unverified announcement is never displayed.** Holding is the
correct outcome, not a degradation.

## 3. What was broken (both found by the new e2e test)

### 3.1 The fetching phone never put the frame on the radio (core)

`core/announce/ingest.mjs` produced a relay copy only for `path === 'ble'`:

```js
if (ctx.path === INGEST_PATH.BLE && this.ownId && decoded.hopCount < decoded.maxHops) { … }
```

Reproduced before the fix (`node /tmp/probe_offline.mjs`, same frame both ways):

```
A fetched over HTTP -> deliver | queued for rebroadcast: NOTHING
same frame over BLE -> deliver | queued for rebroadcast: yes hop=1
```

The two phone engines *do* queue a fetched frame (both take the §6.1 step 7 branch above), so core disagreed with
both ports — and core is what a port gets written from. The condition conflated two different statements:

* "a fetch is not a hop" — true, and still true: the received `hop_count` stays the desk's `0`, nothing is
  renumbered;
* "therefore queue nothing" — false, and it is exactly the link the offline relay hangs on.

**Fix:** one condition, `if (this.ownId && decoded.hopCount < decoded.maxHops)`. The copy handed to the radio is
hop 1 with the fetching phone in the trace, payload and signature byte-identical, so it still verifies two hops away.

### 3.2 A frame that stopped waiting never resumed travelling (core)

`addOrgKey` returned the re-verified announcements but not the relay copy, so a phone that had been *holding* a
frame verified it and then quietly transmitted nothing further. Both engines do resume (Android re-enters
`onReceiveRaw`, iOS re-enters `handleIncomingRawFrame`, both of which enqueue). **Fix:** `addOrgKey` now also
returns `relayed: [frameHex…]` (empty when the budget is spent or the frame was refused), and both `addOrgKey` and
`addOrgKeys` expose it.

Neither fix changes a byte on the wire, and neither adds an opcode: they only restore the two places where the
reference stopped short of what both apps already do.

## 4. The end-to-end proof

`tools/e2e/announce_offline_relay.test.mjs` — 8 tests, runs on any machine, **no host is contacted**:

* boots the **real** organizer backend in-process (`createOrgServer`, `127.0.0.1`, `:memory:`, stub heat upstream);
* publishes a **real** desk-signed announcement through `POST /org/v1/announcements`;
* phone A enrols (`POST /device/v1/enroll`), fetches `GET /org/v1/keys` and `GET /device/v1/announcements` over
  **real HTTP**, and the fetched rows go through the ordinary ingest — including the row/frame agreement check, so
  a desk row that disagreed with its own frame would fail here;
* every other phone has **no network at all**: `Phone.online = false` throws on any request, and each test asserts
  `httpCalls === 0` for the offline phones, so "airplane mode" is proved rather than assumed.

```bash
node --test tools/e2e/announce_offline_relay.test.mjs
```

| # | test | what it pins |
|---|---|---|
| 1 | fetch → relay → offline phone with no key **holds**, then verifies on key import | the whole chain; signed bytes identical end to end; `src_id` is the desk's; hop 1; expiry unchanged |
| 2 | holds while no key exists, never displays | holding is invisible; a forgery that arrives while the key is missing is *also* held (§7.1 checks `key_id` before the signature) and is **refused** when the key lands |
| 3 | a held frame dies with its own TTL | a late key verifies nothing (`expired`), never resurrects |
| 4 | A → B → C, both offline phones show it once | two hops, identical signed payloads, desk verifier still accepts, duplicate echo ignored |
| 5 | a middle phone **without** the key cannot pass it on | the documented delivery reality, and that one key import revives the chain |
| 6 | offline ≠ gullible | a peer-forged body is `drop:signature` even with no internet |
| 7 | the displayed text is the frame's, never the row's | a proxy-written `title`/`body` cannot reach the screen |
| 8 | invariant sweep | every frame any phone displayed verifies against the desk key |

Also extended: `core/announce/ingest.test.mjs` now asserts that a fetched frame *is* queued (and that the copy is
identical to the BLE path's), and that a re-verified held frame is handed back for the radio.

## 5. Operator steps — demo it with one phone in airplane mode

Everything below is on builds that are already installed. Two phones minimum, three for the full chain. The desk
must be reachable from **one** phone only.

**Pre-flight (once, on the desk host — never prints the seed):**

```bash
cd /opt/linkup-org/current
node tools/org/desk_org_uri.mjs --env-file /etc/linkup-org/org.env --label "Nibiru desk"
# prints key_id, pk, src_id and one line:  linkup://org?v=1&kid=1&pk=<64 hex>&l=Nibiru%20desk
```

Keep that URI on a note you can type or scan. It is the **offline** key path (Path A in `ANNOUNCE-KEY-TRUST.md`
§2) — the only one that works with no internet.

**Phone A (the one with internet):**

1. Join the venue Wi-Fi / enable mobile data. Open LinkUp, go to **Announcements**.
2. Wait ≤ 60 s for the poll (`GET /device/v1/announcements`, keys piggyback on `GET /org/v1/keys`). The
   announcement appears on A.
   *If nothing appears:* the phone has no desk key yet — import it with the URI above (Android: Organizer → import
   card → Paste. iOS: QR screen → Paste link), then re-open Announcements. The desk's `src_id` in the dialog must
   match what `desk_org_uri.mjs` printed.
3. Keep LinkUp in the **foreground** on A and near phone B. A now re-broadcasts what it fetched
   (`RelayEngine` step 7). Nothing else to do.

**Phone B (airplane mode — the receiving phone):**

4. Turn **airplane mode ON** (or: Wi-Fi + data off, Bluetooth back on afterwards). Do not import the desk key yet.
5. Bring B within a few metres of A, LinkUp open. B **holds** the announcement: nothing appears. That is correct —
   this is the moment the old code lost the alert, and the moment we deliberately do not guess.
6. Now add the desk key on B **offline**: the same `linkup://org?…` URI by paste or QR. On confirm, B re-verifies
   the held frame through the ordinary receive path and the announcement **appears**, with `src_id 332fdabf…` in
   the organizer list.
7. Sanity check that nothing was trusted early: repeat with a *wrong* URI (any other `pk`). B keeps holding,
   nothing is displayed, and no error is shown — the frame is simply unverifiable garbage to that phone.

**Phone C (optional, proves the second hop):**

8. Airplane mode ON, desk key already imported on C (do it while it still had a connection, or paste it offline).
   Put C within range of **B** and out of range of A. B verified the frame, so B transmits it; C shows the same
   announcement with hop count 2.
9. If C does *not* get it when only B is in range: B is holding, not verified (step 6 skipped). A middle phone that
   cannot verify does not forward — by design, see §6.

**What the audience should take away:** the announcement on B and C is the desk's, byte for byte; the phones that
relayed it could not have written it, and the phone that had no key showed nothing until it could check.

## 6. Delivery realities (state these before someone calls them bugs)

1. **A middle phone without the key does not forward.** It cannot verify, so it holds and transmits nothing. The
   chain resumes the instant it gets the key (test 5). For a 3-phone demo either put two offline phones in range of
   the internet phone, or import the desk key on the middle phone too.
2. **A held frame is bounded by its own `ttl_sec`** (desk default 1800 s; 60 s in the TTL test). A key that arrives
   after expiry shows nothing.
3. **Holding is RAM-only on both phones.** An app kill loses the held frame; the desk re-serves it over HTTP to
   whichever phone can still fetch.
4. **Holding is not a warning.** Nothing is displayed, no badge, no error: an unverifiable announcement is nothing
   until it can be checked.
5. **A forgery arriving while the key is missing is indistinguishable from the genuine frame** (§7.1 looks up
   `key_id` before it checks the signature), so it is held too — and refused when the key lands. The cost is a
   wasted wait slot, never a displayed lie.

## 7. What remains Mac/device-only

* Nothing new to compile: this branch touches `core/` and `tools/` only. No Swift, no Kotlin, no Xcode.
* The chain is proved against the real server in-process; a **physical** 2/3-phone Airplane-Mode run stays on
  `docs/TEST_MATRIX.md` Gate 2, and the steps in §5 are the script for it.
* Both apps' key fetch needs a deployment that actually serves `GET /org/v1/keys`; the test serves it from the real
  route, the fleet needs the ORG-KEYS deploy (`ANNOUNCE-KEY-FETCH.md` §5).
* No deploy, no trust store touched (both `org_keys.json` stay `[]`), no live host contacted.
