# Cross-model review — `fix/pair-ack-stale-bond` (`9b14579`, task 632ae482)

**Verdict: APPROVE WITH CHANGES** (ship it if the three changes below land or are explicitly deferred with reasons).

Reviewed: `9b14579` — "retry a stale-bond peer while a pairing ACK is urgent", base `feat/field-build-all c677c79`,
one commit, four files (`LinkUpBLEManager.swift` +26/−4, `AppState.swift` +3 doc only, `StaleBondBackoffTests.swift`
+42, `android/.../RelayEngine.kt` +3 comment only).

Reviewer lane (Linux, Swift 6.3.2, no Xcode, no phone):

```
$ swiftc -parse ios/LinkUp/BLE/LinkUpBLEManager.swift ios/LinkUp/AppState.swift \
      ios/LinkUpTests/StaleBondBackoffTests.swift ios/LinkUp/BLE/CentralPeerBinder.swift
    -> clean (parse only; CoreBluetooth does not exist here)
$ tools/ios/central_peer_binder_tests.sh
    Executed 11 tests, with 0 failures (0 unexpected) in 0.003 (0.003) seconds
```

That second line is the review's own addition (`tools/ios/central_peer_binder_tests.sh`, on
`fix/uwb-range-stale-token`): the binder suite is Foundation-only and had no Linux harness, so the security half of
this review was previously unverifiable without a Mac.

## What the change does

`isStaleBondBackoff(peripheralId:now:)` is a 60 s window set by a `CBError 14` (`peerRemovedPairingInformation`).
The fix adds `isStaleBondBlockingConnect(peripheralId:now:)` — the window still blocks, **except** while *any*
delivery is urgent, when it blocks only for `urgentStaleBondRetryInterval` (3 s) after the failure — and swaps the 60 s
gate for it in three places (`beginUnknownPeripheralConnect`, `evaluateKnownPeer`, `canConnectKnownPeerForTesting`).
`isInStaleBondBackoff` itself, the "Forget Device" banner and the 60 s constant are untouched, so outside an urgent
window nothing changes. The arithmetic `failedAt = backoffUntil − pairingErrorBackoffSeconds` reconstructs the failure
instant correctly (`handleDisconnectError` sets `now + 60` from the same constant).

## The five questions

### 1. Does it change the outcome for a FRESH pair with flag OFF, or only narrow a race?

**It narrows one real, observed race — it does not change the outcome of the class.** Mechanically, transcribed and
run (see §Model output below): with an urgent window and a stale bond, the gate stops blocking at +3 s instead of
+60 s, i.e. up to 10 connect attempts inside the ACK's 30 s TTL instead of 0. That is decisive **only when the cause
was `CBError 14`**, which the cited trace supports (`stale_bond x33` vs `identity ok x12`).

What it does not touch: the routing rule (`eligibleFrames` skips a frame at `hop_count == max_hops` unless
`dst_id == peerId`, so the responder must personally hold an IDENTITY link to the scanner), the TTL/timeout
equality (`friendAckTTLSec == outboundAckTimeoutSec == 30`), and the missing `FRIEND_REQ` retry. A fresh pair whose
ACK is lost for any of those reasons still fails exactly as before, with the same wrong copy.

### 2. Can a stale `CBPeripheral` be treated as the peer, or a stale bond deliver an ACK to the wrong peer?

**No — no new identity confusion, and the reason is structural, not incidental.**

* The diff does not touch `CentralPeerBinder.swift`, `identityByPeripheralId`, `latestPeripheralIdByUserId`,
  `peripheralsById` or the prune. `git diff --name-only c677c79..9b14579` is the four files above.
* The change relaxes only a *time* gate. Every path it unblocks still ends in an IDENTITY read
  (`beginUnknownPeripheralConnect` → `didUpdateValueFor identityCharacteristic` → `identityByPeripheralId[...] =
  identity`), which is the only thing that can name a handle; a retry can therefore only discover identity sooner,
  never mislabel it.
* A mis-dialled delivery cannot pair the wrong phone: the `FRIEND_ACK` is signed by the responder over `dst_id = S`
  and the echoed `req_msg_id`, and the initiator verifies it against the *scanned QR's* `ik` plus its own session's
  `reqMsgId`. A wrong recipient is a `destination`/`badSignature`/`unknownReq` drop, not a pairing.
* The binder's 11 tests still pass on the same tree (`tools/ios/central_peer_binder_tests.sh`, above), including
  "a merely decodable write never binds" and "a relayed frame never binds" — the properties the earlier identity hole
  was about.

The one security-adjacent issue is **scope, not identity** — see change 1.

### 3. Timing: is the ACK kept strictly inside the initiator's wait? Is the REQ retried at most once and idempotent?

**No invariant is added, and no constant is touched.**

* The responder may still *send* an ACK up to `ackCreatedAt + friendAckTTLSec`, while the initiator stops waiting at
  `reqCreatedAt + outboundAckTimeoutSec`. With the responder answering ~1 s after the REQ, that is a ~1 s tail in
  which a successful send is already useless (it arrives as `unknown_req` after `tickTimeouts` cleared
  `outboundSession`). A send *started* at +27 s can also finish after +30 s: connect + IDENTITY + write is not
  instantaneous.
* The 3 s cadence makes attempts denser (10 in 30 s), which is the point, but it also means the last one lands on the
  initiator's deadline rather than safely before it.
* `FRIEND_REQ` is still never retried: `grep` finds `buildRetryConfirmIfDue` for `FRIEND_CONFIRM` only, and no
  re-origination of the request. So "at most once and idempotent on the responder" is satisfied vacuously for the
  REQ — and the reason a lost REQ is unrecoverable is unchanged. (The responder *is* idempotent for a retransmitted
  REQ with the same nonce bytes: `seenRequests` answers again without a second prompt; a *new* REQ while
  `activeInboundPrompt != nil` is dropped `promptBusy`, so no double SAS either.)

Proposed (change 3): stop the responder's attempts at `queuedAt + outboundAckTimeoutSec − margin` (the
`PendingPairingAck` already carries `queuedAt`, ≈ the REQ instant), or raise the initiator's wait above
`friendAckTTLSec + worst-case route` (e.g. 45 s). Either makes "the ACK is either inside the wait or not attempted"
a property instead of luck.

### 4. Is the change observable in the LINKUP-ACK trace?

**Only indirectly.** The commit adds no log event (`git diff … | grep '^+.*log' ` is empty). What a flag-OFF run shows
after the fix is *more* `gatt_disconnect reason=stale_bond` lines per peer inside the urgent window (the retries) and,
if one succeeds, the existing `pairing_ack_tx_path`. So "was it the stale bond?" is inferable from the *count* of
`stale_bond` lines, not named. For "one flag-OFF field run names the stage", add one line — change 2.

### 5. Does it make the mutual-scan fallback behave differently?

**No.** `QRMutualScanFallback.swift` references no pairing delivery at all (`requestUrgentDelivery`,
`startOutboundPairing`, `pairingEngine`: no hits), so with the flag ON no ACK exists and this fix is a no-op; with the
flag OFF `handleScannedQRURI` runs the code it ran before, and the fallback decision (`decide`) is untouched. The one
coupling worth knowing: because urgency is *global* (change 1), a fallback-ON pair sets no urgent window at all, so
the fix cannot accidentally help it either.

## Changes requested

1. **Scope the relaxation to the peer whose delivery is urgent.** `hasUrgentDelivery(now:)` is "any peer", while the
   gate is per peripheral; the model below shows a 15 s urgent window held for peer Z unblocking a stale-bond retry
   for peer Q's peripheral. That includes the RANGE carrier window (`sendDebugRangeCarrier` → 15 s), so Find running
   in a crowd now spends radio slots retrying unrelated broken bonds. Minimal fix: an
   `urgentDeliveryUntilByUserId[peerId(for: peripheralId)]` lookup, or a second map set only by the pairing ACK /
   RECEIPT paths. If the per-peripheral → peer lookup is unavailable (the unidentified case), keeping the global rule
   with a comment saying so is acceptable — but say it.
2. **One log line so a flag-OFF run names the stage**: on granting a stale-bond retry inside an urgent window, emit
   e.g. `pairing_ack_retry peer=<8 hex> stale_bond_retry=1 attempt=<n>` (no token, no id beyond the existing 8-hex
   convention), and keep `pairing_ack_tx_path` as the success event. Then "was the ACK sent, received or dropped" is
   readable without counting disconnect lines.
3. **Bound the attempts by the initiator's deadline** (see question 3), so a late send cannot be wasted by
   construction.

## Tests Alex should add (they cannot run on Linux — `LinkUpBLEManager` needs CoreBluetooth)

```swift
/// PAIR-ACK-STALE-BOND, review: the relaxation must belong to the peer whose delivery is urgent.
func testUrgentDeliveryForOnePeerDoesNotUnblockAnotherPeersStaleBond() throws {
    let (manager, _) = try makeManager(logURL: logURL)
    let qPeripheral = UUID(), zPeripheral = UUID()
    let q = try XCTUnwrap(Data(hexString: "16fd95ca245620af")), z = try XCTUnwrap(Data(hexString: "aaaa..."))
    manager.handleDisconnectError(for: qPeripheral, peerId: q, error: staleBondNSError(), defaultReason: "normal")
    manager.requestUrgentDelivery(for: z, windowSeconds: 15)          // urgency belongs to Z, not Q
    XCTAssertTrue(manager.isStaleBondBlockingConnect(peripheralId: qPeripheral,
                                                     now: Date().addingTimeInterval(4)))
}

/// PAIR-ACK-STALE-BOND, review: an ATTEMPT must not start after the initiator stopped waiting.
func testARetryAttemptIsNotStartedAfterTheInitiatorDeadline() throws { /* queuedAt + outboundAckTimeoutSec */ }
```

## Model output (transcription of the pushed gate; `swiftc` on Linux, no CoreBluetooth)

```
Q1  urgent window held for the ACK peer (Q), 3.5 s after Q's bond failed:
    blocking at +3.5s = false   (the connect is now attempted; the fix does what it says)
Q1b same failure, but NO urgent window:
    blocking at +3.5s = true    (the 60 s backoff, unchanged)
Q2  SCOPE GAP - urgent window held for a DIFFERENT peer (Z), Q's peripheral stale-bonded:
    blocking at +3.5s = false   (a retry for Q was granted by an urgency unrelated to Q)
Q3  TIMING - initiator gives up at REQ+30s, responder's ACK lives 30s from its OWN creation:
    ACK may still be SENT up to 31s after the REQ, initiator stops waiting at 30s
    useless tail = 1.0s, with the 3 s cadence attempts at +[3,6,9,12,15,18,21,24,27,30]
```

Stated plainly: this is a transcription, not the compiled manager — the gate lives in a file Linux cannot build. It
reproduces the pushed predicate line for line (quoted in the harness), and it is the only way to exercise it here.
