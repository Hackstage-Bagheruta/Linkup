# Re-review — `fix/range-carrier-central-peer` @ `4bc09c6` (b476a32 + 1)

Same lane, second round. Scope: are my three blockers **closed in behaviour**, not just in the commit message,
and does the residual Alex states honestly change my ruling? Review only — nothing merged, nothing pushed to his
branch. My pins live on `review/range-carrier-r2` (`ios/LinkUpTests/CentralPeerBinderR2Tests.swift` + the new
Foundation-only lane `tools/ios/central_peer_binder_tests.sh`).

## Verdict: APPROVE

Executed on this host (Swift 6.3.2, Linux, no Xcode):

```
$ tools/ios/central_peer_binder_tests.sh
  CentralPeerBinderTests    11 tests   (Alex's, all pass)
  CentralPeerBinderR2Tests   9 tests   (mine: the three blockers as tests, all pass)
Test Suite 'All tests' passed … Executed 20 tests, with 0 failures (0 unexpected) in 0.187 seconds
swiftc -parse: CentralPeerBinder.swift, LinkUpBLEManager.swift, AppState.swift, FrameCodec.swift → all parse OK
```

## Blocker 1 — verified seed: CLOSED

The write path no longer binds anything (`didReceiveWrite` lost the `learn` call entirely), and the only binding
entry point has **one** call site:

```
$ grep -rn "bindVerifiedWriter" --include=*.swift ios/
ios/LinkUp/AppState.swift:1646:   bleManager.bindVerifiedWriter(centralId: centralId, userId: frame.srcId, hopCount: frame.hopCount)
ios/LinkUp/BLE/LinkUpBLEManager.swift:797:  public func bindVerifiedWriter(...)      # the definition
```

That call is inside `handleIncomingLoc`'s `case .accepted`. What `.accepted` costs an attacker (all checked in
`LocationSharingEngine.handleIncomingLocFrame`, `:149-190`):

- `maxHops == 0 && hopCount == 0` (`:157`) — hop is enforced twice, binder-side and here;
- `dstId == ownId` (`:163`), `payload.count == 44` (`:166`), TTL 1..60 + ±300 s skew (`:172-179`);
- `senderX25519PublicKey` must be present, 32 B, a valid X25519 key — **else `.drop(.unauthorizedPeer)`**
  (`:180-184`). The key comes from `pairedFriends.first(where: { $0.id == frame.srcId })?.x25519PublicKey`
  (`AppState.swift:1638`), so an unpaired `src_id` cannot reach `.accepted` at all;
- the AES-256-GCM AEAD then has to open under that **friend's static key**, so the bytes were produced by the
  friend (or someone with the friend's static private key).

A spoofed hop-0 `MSG`/`FRIEND_REQ`/`BCAST` therefore binds nothing: those types never reach `handleIncomingLoc`.
Only LOC binds. Test: `CentralPeerBinderR2Tests.testHopAboveZeroNeverBindsEvenWhenCallerClaimsVerification`,
`testUnpairedShapedIdsNeverBind`, `testParkedCarrierIsOnlyReleasedByItsOwnCentralsBinding`.

**The synchronous-window assumption, honestly.** `AppState` sets `currentRxWriterCentralId` immediately before
`handleIncomingRawFrame` and clears it with `defer`, both inside one `Task { @MainActor }`. I checked the three
ways it could go wrong:

1. *Two centrals writing concurrently*: `didReceiveWrite` runs on the serial `bleQueue` and enqueues one
   main-actor task per write; the main actor runs them one at a time. Each task sets its own value and clears it
   before the next runs — no interleaving, no cross-wire.
2. *Staleness*: `defer` runs on every exit path; the value cannot outlive the call.
3. *Re-entrancy*: this is the load-bearing condition — `handleIncomingRawFrame`'s 38-line body contains **zero**
   `await`, `Task {}`, `DispatchQueue` or `async` (checked mechanically), so the window is atomic. The other
   callers (`reverifyHeldOrganizerFrames` from the async `refreshOrganizerKeysIfDue`, and
   `confirmPendingOrganizerKeyImport` from the UI) run with the value `nil` and can never nest inside a write.
   **If anyone ever adds an `await` or a `Task` to `handleIncomingRawFrame`, two writes could interleave and a
   LOC from central B could bind central A.** That is worth one sentence in the body of that function ("must stay
   fully synchronous — `currentRxWriterCentralId` is valid only inside it"), or, cleaner, passing the centralId
   down as a parameter so there is no ambient state at all. **Nit, not a blocker**: the invariant holds today and
   is stated in the property's comment.
4. *Non-LOC accepted paths*: none. `bindVerifiedWriter` has exactly one caller, and it is the LOC branch.

One behavioural consequence, for the field log: a binding now needs an authenticated LOC from that friend, i.e.
location sharing on. The Find/Radar flow sends LOCs (`radar3Tick` → `originateLoc`, `AppState.swift:1407/1439`),
so the demo path is covered — but with location sharing off, carriers stay parked and are refused exactly as
before this work. That is the correct failure mode, not a regression.

## Blocker 2 — global sweep + window: CLOSED

`park()` now calls `sweep(now:)` first, and `sweep` walks **every** central by age and drops empty queues
(`CentralPeerBinder.swift:60-68`). `parkedMaxAgeSec` is 8, documented as `UWBRangeTokenExchange.responseWindowSec`.

Tests, both passing: `testTwoHundredCentralsCannotPinMemoryAcrossWindows` — five waves of 200 handles, each wave
reclaims the previous one, ending at exactly 200 live centrals (this is the 201-central case); and
`testVanishedCentralIsSweptByAnotherCentralsPark` (an unrelated phone's `park` reclaims a central that never wrote
again). `testParkedWindowIsTheExchangeResponseWindow` pins 8 s from both sides: 7.9 s releases, 8.1 s does not,
so **no carrier can outlive the request it answers**, and a late release can only ever be judged
`staleToken`/`timedOut` by the exchange's live-nonce check.

## Blocker 3 — forget on unpair: CLOSED

`forget(userId:)` drops every binding naming that id (`:56-58`), and `AppState.removeFriend` calls
`bleManager.forgetWriterBinding(userId:)` as its **first** statement after the guard (`:3339`), before FLAG_STOP,
before the friend record is removed. Tests: `testForgetDropsEveryBindingThatNamesTheRemovedFriend` (two handles for
the same phone), `testForgetLeavesOtherFriendsAlone`, `testForgottenFriendIsNotSilentlyRestored`.

- *Unpair from the peer's side* needs no action here and gets none, correctly: attribution follows **our** local
  pairing record. While we still list them as a friend, naming them is right; the moment *we* remove them,
  `forget` runs, and a later LOC from them cannot re-create the binding because `pairedFriends` no longer holds
  their X25519 key → `.drop(.unauthorizedPeer)` → `bindVerifiedWriter` is never called. No resurrection.
- *Transport stop* still clears everything (`removeAll`), unchanged.
- Radar close / background still do **not** forget, and I still think that is right: the binder holds public ids
  only, no secrets, and clearing would refuse legitimate carriers until the next LOC. The privacy boundary is
  unpair, and it is now wired.

## The residual — my ruling

Alex's residual: a hop-0 LOC addressed to me, re-written unchanged by an attacker before the friend's own copy
arrives, passes the AEAD and binds the attacker's central to the friend; dedup then drops the real copy.

**My reading is that the window is narrower than that phrasing, and the ruling stands: acceptable for the demo
build, not acceptable for main.** Two facts make it narrower:

1. **LOC is direct-only, so no relay can carry it.** `FrameType.isDirectOnly` includes `.loc`
   (`FrameCodec.swift:25-32`), `isRelayable == !isDirectOnly`, and both relay engines gate on it
   (`RelayEngine.swift:504`, `RelayEngine.kt:581`). A store-and-forward relay therefore cannot obtain or forward a
   LOC **at all** — the attacker must *capture* the bytes (radio-level interception) rather than merely be a relay
   "in position".
2. **The precise precondition is "captured, and injected before that `msg_id` reaches me"**, not "before the
   friend's copy is written": dedup keys on `msg_id` and a LOC's TTL is 1..60 s with ±300 s clock skew
   (`LocationSharingEngine.swift:160-179`), so a copy captured earlier (a failed write, an RF capture) can be
   injected slightly later and still beat the friend's copy. Still capture-dependent, still DEBUG-only.

So: demo build — YES, the on-stage risk needs an attacker who already owns the radio link; main / when RANGE leaves
`DEBUG` — NO, it needs the signed `RANGE` carrier (option a), exactly as he says. Ruling confirmed, not widened.

## His request: the Android hop-increment site (and a correction of mine)

**File: `android/app/src/main/java/org/linkup/app/protocol/FrameCodec.kt`, `fun withRelayHop(frame, relayId)`,
increment on line 448 (`hopCount = frame.hopCount + 1`), doc comment at 438-441.** Android's equivalent of iOS
`relayed(by:)` is called `withRelayHop`, which is why my first-round grep for `.relayed(` came back empty — that
was the iOS name, and **my earlier "no callers in main" statement was wrong; I withdraw it.**

The comment belongs on the **caller**, not only the helper: `android/app/src/main/java/org/linkup/app/protocol/RelayEngine.kt:589`

```kotlin
relayedFrame = if (locallyFetched) frame else FrameCodec.withRelayHop(frame, ownUserId)
```

because `locallyFetched` (`LinkUpBleService.kt:704`) re-emits a fetched frame **without** the hop increment — i.e.
at hop 0 while carrying someone else's `src_id`. That is safe for the iOS binder **only** because `.loc` is
direct-only, so a fetched frame that goes out at hop 0 is never the one frame type that can bind. Suggested
wording for the comment:

```kotlin
// hop_count == 0 must keep meaning "originated here": the iOS writer binder (CentralPeerBinder) trusts a hop-0
// frame whose src_id is the writer. The locallyFetched branch is the one place a re-emitted frame keeps another
// phone's src_id at hop 0, and it is safe only because the binder's only seeding type (LOC) is direct-only and
// therefore never reaches this branch. Do not make a direct-only type relayable, and do not serve a fetched
// frame at hop 0 to a path that can bind a writer.
```

## Summary for the merge

| Blocker | Status | Proof |
|---|---|---|
| 1 verified seed | **closed** | one call site (`AppState.swift:1646`, LOC `.accepted` only), AEAD under the paired friend's static key, `unauthorizedPeer` for unpaired, hop enforced twice; 3 tests |
| 2 global sweep + 8 s window | **closed** | `sweep` in `park`, 200-centrals × 5 waves bounded, 7.9 s vs 8.1 s boundary; 3 tests |
| 3 forget on unpair | **closed** | `removeFriend` first line → `forgetWriterBinding`; peer-side unpair cannot re-bind (no X25519 key); 3 tests |
| residual | **acceptable for demo, NOT for main** | narrowed: LOC is direct-only, so capture required; closing it needs the signed RANGE carrier |
| nits (non-blocking) | 2 | state the "must stay synchronous" invariant on `handleIncomingRawFrame`; comment the `locallyFetched` hop-0 branch at `RelayEngine.kt:589` |

Not verified here and not claimed: `didReceiveWrite`/`handleIncomingLoc` at runtime (CoreBluetooth and UIKit do not
exist on Linux — those verdicts are source reading, plus `swiftc -parse`), any two-phone run, any real `NISession`,
any Release build.
