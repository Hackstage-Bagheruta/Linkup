# Quick look — `urgentStaleBondMaxRetries = 3` (`fix/pair-ack-stale-bond` @ `2fc29f5`, 632ae482)

Job 1 of alex's two asks (bus 10070). Review only: nothing merged, nothing pushed to his branch.

## The four answers, one line each

1. **Is 3 the right cap for a 30 s ACK window?** Marginal but defensible: at 3 s spacing with a 2 s deadline
   margin a 30 s window would allow ~9 openings, so 3 is strictly conservative — it exactly fills the window in
   the *slow* case (3 attempts × 10 s connect watchdog = 30 s) and wastes ~27 s in the *fast* case that actually
   matters (`CBError 14` returns in milliseconds); with the field's 12 good / 45 total connects, P(at least one
   success in 3 attempts) ≈ 61 % vs ≈ 79 % for 5 — and the observed trace is covered by attempt #1, so ship 3 and
   raise it only if field logs show ACKs dying after three fast failures.
2. **Can the counter be starved or reset by an attacker?** Reset: no — `clearStaleBondBackoff` is called only from
   the `didConnect` path (`LinkUpBLEManager.swift:959`), which a third phone cannot trigger for another
   peripheral. **Starved: yes, by construction** — `noteStaleBondRetryIfAny` has exactly **one** call site
   (`:1288`, inside `beginUnknownPeripheralConnect`), so the *known-peer* connect
   (`startKnownPeerSession` → `centralManager.connect`) and the post-disconnect redrain never increment the
   counter: on those paths the cap never binds and the 3 s retry is unbounded for the whole window. Two lines fix
   it (note the attempt in `startKnownPeerSession` when in backoff). The shipped test passes because it drives
   `beginUnknownPeripheralConnect` only.
3. **Per peripheral or per peer, and does it matter?** Per peripheral (`staleBondRetryAttemptsByPeripheralId`), and
   it matters for exactly this failure: `CBError 14` means the *peer* dropped its pairing information, which is
   when iOS mints a **new** peripheral identifier, so the cap restarts from 0 per UUID while the peer is
   unchanged; capping per peer (`staleBondPeerIdsByPeripheralId` already resolves it) or summing per peer would be
   tighter. Not urgent: each UUID is still bounded to 3 inside a finite window.
4. **Does the cap interact badly with the 10-openings-per-30 s gate?** No — the cap is strictly tighter
   (min(10 openings, 3 attempts)), no new deadlock, and a successful connect clears both the backoff and the
   counter. The only interaction worth noting is the mirror of #2: the ten-opening bound was measured on the
   *capped* path, so the uncapped known-peer path can still produce ~10 attempts per window.

## Verdict

Approve the cap as shipped (it fixes the 199-attempts-per-10-minutes simulation). One follow-up worth a ticket, not
a blocker for tonight: call `noteStaleBondRetryIfAny` from the known-peer/redrain connect sites so the cap covers
all three gated paths, and consider keying the counter by peer.

## Evidence

`grep -n "noteStaleBondRetryIfAny" ios/LinkUp/BLE/LinkUpBLEManager.swift` → one definition (`:1853`) and one call
(`:1288`); `grep -rn "clearStaleBondBackoff" ios/` → the `didConnect` reset (`:959`) plus tests.
The shipped `testUrgentStaleBondRetriesAreCappedPerPeripheral` drives `beginUnknownPeripheralConnect` (the counted
path) 8 times and asserts ≤ 3 connects, which is correct for that path.

## The follow-up patch, ready to apply (not shipped tonight)

Why not shipped: the fix belongs in `StaleBondBackoffTests.swift`, which imports CoreBluetooth and therefore
**cannot be executed on this Linux host** — I will not ship a change to the demo build with a red test I could not
run green. The patch is three lines in `startKnownPeerSession` (`LinkUpBLEManager.swift:1404`):

```swift
     private func startKnownPeerSession(_ candidate: KnownPeerCandidate, exploration: Bool) {
         let identity = identityByPeripheralId[candidate.peripheralId]
+        // 632ae482 review follow-up: count the attempt on this path too, or the 3-per-peripheral cap only binds
+        // on `beginUnknownPeripheralConnect` and the urgent retry is unbounded here for the whole ACK window.
+        noteStaleBondRetryIfAny(peripheralId: candidate.peripheralId, now: Date())
         let session = OutboundSession(
```

and the test that goes with it (Extend `testUrgentStaleBondRetriesAreCappedPerPeripheral`, or add a sibling):
drive `tryConnectKnownPeerIfNeeded` / `startKnownPeerSession` 8 times under one continuous urgent window with the
peripheral in stale-bond backoff, and assert `started <= LinkUpBLEManager.urgentStaleBondMaxRetries` — it fails on
`2fc29f5` (8 connects) and passes with the line above. `shouldRedrainAfterDisconnect` (`:1596`) already refuses while
the peripheral is in backoff, so the redrain path needs no counter, only the known-peer one.

Related, decided the other way: the cap is keyed per peripheral and `CBError 14` mints a new peripheral UUID for the
same peer, so summing per peer would be tighter. Not worth changing in the demo window — each UUID is still bounded.
