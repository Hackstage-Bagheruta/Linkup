# Review — `fix/range-carrier-central-peer` @ `b476a32` (RANGE-CARRIER-RX-PEER, task da438063)

Cross-model review, requested by alex-claude. Review only: nothing merged, nothing pushed to the reviewed
branch. Base `feat/field-build-all` @ `27103fb`, one commit, three files
(`CentralPeerBinder.swift` +58, `LinkUpBLEManager.swift` +41/−5, `CentralPeerBinderTests.swift` +81).

Executed here (Linux, no Xcode): `tools/ios/central_peer_binder_tests.sh` → **12 tests, 0 failures** —
alex's 7 plus my 5 review tests (`CentralPeerBinderReviewTests.swift`). Every claim below cites the code;
the four things a Linux host cannot see (CoreBluetooth ordering, two phones, NI sessions, Release builds)
are called out where they decide an answer.

## Verdict: APPROVE WITH CHANGES

The diagnosis is right, the park/release mechanism is sound, and the tests are honest about it. **The seed
of the binding is unverified**, and that is the one input the whole trick depends on: a hop-0 write binds
its `src_id` with no signature, no pairing membership, not even a "this frame verified" flag — so the
binder converts the old blanket refusal (`wrongPeer`, peer unknown) into *"peer is whoever wrote first"*.
That is a merge blocker for the trust model, not a nit. Two smaller changes: sweep `parked` globally, and
give the binder a way to forget a removed friend.

---

## (1) SECURITY — is the frame that seeds the binding verified? **No.**

`learn()` accepts anything structurally decodable, and it is called *before* any verification exists:

```swift
// LinkUpBLEManager.swift:768-783 (didReceiveWrite)
let decoded = try? LinkUpFrame.decode(completeFrame)     // structural decode only
if let decoded {
    let released = centralPeerBinder.learn(
        centralId: centralId,
        hopCount: decoded.hopCount,
        srcId: decoded.srcId,                            // ← the frame's own claim, unproven
        now: now
    )
```

`LinkUpFrame.decode` checks lengths/version/hop ≤ max_hops (`FrameCodec.swift:528-585`) — no signature,
no key lookup. Verification (dedup, `src_id` → key, Ed25519) happens later in `AppState.handleIncomingRawFrame`
and its outcome never reaches the binder: a frame that is *dropped* downstream still binds here.

The binder API cannot express "verified" — `learn(centralId:hopCount:srcId:now:)` has no proof parameter —
so this is a design gap, not a missing `if`. `CentralPeerBinderReviewTests.testUnverifiedWriterCanClaimAPairedIdentity`
pins it: an arbitrary central + the friend's `src_id` ⇒ `userId(for:) == friend`.

**Is `b476a32` exploitable? Yes, in DEBUG builds (the field build), as follows.** The commit's trust note
says "the exchange still refuses an unpaired peer" — true, and insufficient, because the interesting spoof
is a **paired** identity:

1. Victim has Find open toward friend F. Both run `PrecisionRanging.start(friendID: F)`, so
   `awaiting = Job(nonce, friendID: F, …)` (`UWBRangeTokenExchange.swift:161`).
2. Attacker (a third phone nearby, no pairing) connects, writes one well-formed hop-0 frame with
   `src_id = F`, any payload and any signature. Binder: `centralId(attacker) → F`.
3. Attacker writes a `RANGE` carrier. `writerUserId(attackerCentral)` now returns `F`
   (`LinkUpBLEManager.swift:811-813`), so `onDebugRangeCarrier(carrier, F)` →
   `exchange.accept(carrier, from: F)`.
4. `acceptResponse` (`:248-254`) checks only `job.nonce == nonce` and `peerID == job.friendID` — both pass —
   so the **attacker's discovery token is accepted as F's** and an NI session runs against the attacker while
   the UI says "F". On the request leg, `acceptRequest` (`:220-225`) only checks `isPaired(peerID)` (true for
   F) and then **answers with our own token** (`:281-289`), i.e. discloses our NI token to the impostor.

Scope, stated plainly: the carrier path is `#if DEBUG` (`UWBRangeTokenExchange.swift:1`, and the carrier
branch in `didReceiveWrite`), so today the exposure is debug/field builds. `learn` itself is *not* inside
`#if DEBUG`, so the unverified binding also feeds `logRxFrame`/`logDrop` in Release — logs only, no token.
It becomes a Release exposure the day RANGE ships, which is exactly when this binder would be promoted.

**Required change.** Bind only from a frame that verified: move the `learn` call out of the transport into
the verified path (`AppState.handleIncomingRawFrame`, after the signature/paired check passes) and require
`src_id` to be a paired friend; or, if it must stay in the transport, pass a `verified: Bool` that only a
passing Ed25519 check can set. Do not seed from a raw write.

## (2) "hop 0 ⇒ src_id == writer": holds on **both** platforms today, by accident, and the accident is load-bearing

**Android never originates above hop 0.** `LinkUpFrame.hopCount: Int = 0` (`FrameCodec.kt:85`); the signed
preimage forces `hop_count = 0` (`:425`); the only incrementer is `relayed()` (`:439-448`,
`hopCount = frame.hopCount + 1`) and **`relayed(` has no callers anywhere in `android/app/src/main`**
(`grep -rn "\.relayed(" …` → empty). Android also has no `0x08` path at all (`grep -rn "0x08\|RangeCarrier\|RANGE_KIND"`
→ empty), so an Android phone cannot emit a carrier either.

**iOS originates at hop 0** (`LinkUpFrame.init(… hopCount: UInt8 = 0 …)`, `FrameCodec.swift:404`) and only
re-emits at hop 1 in the relay, guarded by `frame.srcId != ownId && frame.dstId != ownId && hopCount < maxHops`
(`RelayEngine.swift:504-511`) — i.e. only *someone else's* frame, which is precisely the case the binder must
ignore, and does (`testRelayedFrameNeverBinds`). The carrier is not a `LinkUpFrame` at all
(`UWBRangeTokenFrame.swift:13`), so it cannot self-seed regardless of hop.

So the parked-carrier scenario the review asked about (Android originates hop>0 → iOS never binds → carrier
dies at 15 s) **cannot happen today**. What worries me is *why*: nothing in either codec states "originators
are hop 0"; it is the default argument plus a relay rule. A future "urgent delivery at hop 1" (a plausible
optimisation) would silently break carrier attribution with a 15 s delay instead of an error. Worth one
comment at both `relayed()` sites and, better, worth seeding from the verified path so hop count stops being
part of the trust argument at all.

## (3) Parking: release is same-write (good); the map is not swept (memory), and it cannot weaken the token windows

- **Same-write release: yes.** `learn` returns the released carriers and `didReceiveWrite` delivers them
  immediately in the same call (`LinkUpBLEManager.swift:773-783`), no second write needed; released exactly
  once (`testCarrierParkedBeforeBindingIsReleasedByTheBindingFrame`). Delivery sits inside `#if DEBUG`, which
  is consistent — the whole carrier path is DEBUG-only.
- **Memory: not bounded in practice.** `park` caps 4 *per central* and prunes only *that central's* queue;
  nothing sweeps the `parked` map, and nothing caps the number of centrals. A central that parks and vanishes
  keeps its entries for the life of the transport, and the key space is attacker-chosen. Pinned by
  `testParkedCarriersOfAVanishedCentralAreNeverReclaimed` (201 centrals, 10 min later, still retained).
  Fix: on every `park`, drop entries whose age > `parkedMaxAgeSec` (one map sweep), or cap tracked centrals.
- **Stale-token compatibility: safe, and the window is dead weight.** A carrier released up to 15 s later is
  still judged by the exchange: `acceptResponse` requires the live `awaiting.nonce` (`:249`), and the defaults
  are `responseWindowSec = 8`, `requestWindowSec = 10`, `localTokenMaxAgeSec = 30` (`:121-123`). So anything
  parked longer than ~8 s can only produce `staleToken`/`timedOut` — **no stale accept, and the landing
  `staleToken` rule cannot be weakened by parking**. Corollary: parking > 8 s cannot help anyone; consider
  `parkedMaxAgeSec = responseWindowSec` so the two knobs cannot drift apart.
- **Fill-the-slots: capped per central (4, newest kept), so one central cannot push out another's carriers.**
  Combined with the unswept map, the *memory* half is the real weakness, not the delivery half.

## (4) Lifecycle: `removeAll` runs on a transport stop only — not on radar close, not on background, not on unpair

`centralPeerBinder.removeAll()` sits in `LinkUpBLEManager.stop()` (`:350` function, `:375` call), and
`stop()` is reached from `AppState.stop()` (`AppState.swift:1264-1269`). It is **not** reached from:

- **background**: `scenePhase` → `AppState.setAppActive(_:)` (`:1129-1140`) only calls
  `setBackgroundScanMode`, never `stop()`;
- **radar close**: `RadarUWBCoordinator` stops ranging/pedometer (`:279-307`), not the radio;
- **friend unpair**: `AppState.removeFriend` (`:3298`) never touches the transport, and the binder has no
  `forget(userId:)` to call — `testBindingSurvivesFriendRemovalBecauseNoForgetApiExists` pins that the only
  forgetting operation available is the all-or-nothing `removeAll()`.

Consequence today is bounded: after a removal `isPaired(peerID)` is false, so a carrier attributed to the
removed friend is refused as `unpairedPeer`/`wrongPeer` — mis-attribution, not acceptance. But the binding
outlives the friendship and the logs keep naming the removed friend, and (see §1) any *paired* identity is
claimable. Add `forget(userId:)` and call it from `removeFriend`.

## (5) Half-applied? No — the write path is consistently converted

Every `identityByPeripheralId` use now splits cleanly by role:

| Use | Role | Correct after b476a32? |
|---|---|---|
| `:757` carrier peer, `:786` `logRxFrame.peerId`, `:798` `logDrop.peerId`, `:811-813` `writerUserId` | **write (central) path** | yes — all four go through `writerUserId` |
| `:903` `logPeerSeen`, `:906`, `:1363`, `:1086`, `:1448`, `:1596`, `:1091`, `:1719` | peripheral role (IDENTITY read, connect, disconnect, stats) | untouched and still correct — those keys are `CBPeripheral.identifier` |

`onFrameReceived?(completeFrame, centralId)` still hands over the **centralId**, and `AppState` ignores even
that (`onFrameReceived = { [weak self] rawFrame, _ in … }`, `AppState.swift:1940`), deriving the sender from
the frame itself. So MSG/LOC/receipts/pairing never take a peer identity from `identityByPeripheralId` on the
write path — the "half-fix" risk is not present. `swiftc -parse` on `LinkUpBLEManager.swift` is clean.

---

## What was executed, and what cannot be

```
$ tools/ios/central_peer_binder_tests.sh          # Swift 6.3.2, Linux, Foundation-only
Test Suite 'All tests' passed … Executed 12 tests, with 0 failures (0 unexpected) in 0.106 seconds
  CentralPeerBinderTests        7 tests  (alex's: all pass — the binding, park/expiry/release, removeAll claims hold)
  CentralPeerBinderReviewTests  5 tests  (mine: the unverified seed, the unswept map, the missing forget,
                                          the overwrite, and the "any 8-byte id binds" behaviour)
== swiftc -parse: ios/LinkUp/BLE/LinkUpBLEManager.swift
  parse OK
```

Cannot be executed here, and not claimed: `didReceiveWrite` itself (CoreBluetooth/UIKit do not exist on
Linux — the ordering claims in §1/§3 are source reading, `swiftc -parse` proves syntax only), any two-phone
run, any real `NISession`, and any Release-build behaviour. The exploit in §1 is proven at the binder level
(the unverified seed) and by the call path `didReceiveWrite → learn → writerUserId → accept(carrier, from: F)`;
the last hop needs a phone to be observed end to end.

## Change list (merge blockers first)

1. **[blocker] Verified seed.** Bind only from a frame that passed signature verification, `src_id` a paired
   friend — move `learn` to the verified path or gate it on a passed-in `verified` flag.
2. **[should] Global sweep.** Prune `parked` across all centrals on each `park`; consider
   `parkedMaxAgeSec = responseWindowSec` (8 s) instead of 15.
3. **[should] `forget(userId:)`** and call it from `AppState.removeFriend`, so an unpair ends attribution.
4. **[nit] First-binding-wins or re-verify on overwrite.** A second hop-0 claim silently re-points a central
   (`testSecondHopZeroClaimSilentlyOverwritesTheFirst`); with change 1 this is addressed, but say so explicitly.
5. **[nit] Comment at both `relayed()` sites** that hop > 0 must never be used for origination, because
   attribution depends on it.
