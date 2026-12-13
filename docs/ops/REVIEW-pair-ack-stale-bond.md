# Review — `fix/pair-ack-stale-bond` @ `9b14579` (PAIR-ACK-STALE-BOND, 632ae482)

Priority review, requested by alex-claude. Review only: nothing merged, nothing pushed to his branch.
Base `feat/field-build-all` @ `c677c79`, one commit, four files.

**Verdict: APPROVE.** The field mechanism is real, the fix addresses exactly it, and the arithmetic fits. Two
non-blocking nits (§6) — one of them is `APPROVE`-with-a-red-test, not a blocker.

Executed on this host (Swift 6.3.2, Linux, no radio): `tools/ios/stale_bond_gate_tests.sh` →
**7 tests, 6 pass, 1 fails by design** (the nit, §5); `swiftc -parse` OK on `LinkUpBLEManager.swift` and on the
extracted `StaleBondRetryGate.swift`.

I extracted his three-line predicate into `StaleBondRetryGate.swift` (Foundation only) and made
`LinkUpBLEManager.isStaleBondBlockingConnect` call it, so the arithmetic below is a **test result on the code that
ships**, not a paraphrase. The refactor is behaviour-identical (same guards, same order, same constants).

## 1. Does the 3 s fit inside the initiator's wait? — Yes, with 27 s to spare, measured

The urgent window *is* the ACK's lifetime: `let ackWindow = TimeInterval(PairingEngine.friendAckTTLSec)`
(`AppState.swift:2579`), and `friendAckTTLSec = 30` (`PairingEngine.swift:171`).

- **Field case:** failure 08:09:08, REQ 08:09:30 = **+22 s ≥ 3 s**, so the gate is already open when
  `requestUrgentDeliveryOnQueue` synchronously calls `tryConnectKnownPeerIfNeeded` (`LinkUpBLEManager.swift:488-495`).
  Attempt at +22 s, ACK TTL expires at +30 s → **0 s lost, 8 s of TTL left**. The old gate returned `true` at +22 s
  (`testFieldTraceTwentyTwoSecondsAfterFailureIsRetriedImmediately` proves both directions).
- **Worst case:** failure immediately before the REQ → first permitted attempt at **+3 s**, leaving **27 s**, i.e.
  more than two 10 s connect watchdogs (`testWorstCaseSlackIsTwentySevenSecondsAndTwoWatchdogs`).

**Honest gap (nit 1, not a blocker).** The 3 s is a *permission*, not a scheduled retry. When the failure lands
<3 s before the REQ, the immediate attempt is refused and the next one waits for the next ranked pass —
`scheduleRankedPass()` is one-shot (`:1406-1414`), there is no periodic pass. In practice the peer is advertising
(the field peer is a phone actively connecting), so a pass arrives in well under 27 s; but the code has no hard
bound. Three lines fix it: when the gate refuses during an urgent window, `bleQueue.asyncAfter` the remaining
≤3 s and re-run `tryConnectKnownPeerIfNeeded`.

## 2. Connect storm, or a second prompt/SAS? — No; four guards, all present

- **Storm bound:** inside one 30 s window the gate opens at most **10** times at 3 s spacing
  (`testOneUrgentWindowIsBoundedToTenGateOpeningsAndThreeAttempts`), and each opening holds a connection slot until
  it fails or the 10 s connect watchdog frees it (`connectWatchdogSeconds = 10`, `:60`) → **≤3 real attempts**.
- **One ACK, one msg_id:** the responder *originates* the ACK once (`relayEngine.originate(ackFrame, …)`,
  `AppState.swift:2573`) and remembers `pendingPairingAckByPeer[peer].msgId`; a retry is a **connect attempt**, never
  a re-origination, so the frame keeps its `msg_id` and dedup applies.
- **Initiator:** a duplicate ACK needs the live session (`PairingEngine.swift:536`, `outbound.nonceB != nil ||
  initiatorWinsCrossedScan`) and its `reqMsgId`, so it cannot open a second SAS.
- **Responder:** `responderSession` already exists, so a repeated `FRIEND_REQ` is `prompt_busy`, not a second prompt.

## 3. Security: no new trust, no stale-bond identity, no wrong peer

`testGateIsPairingStateAgnostic` proves the predicate is a pure function of `(failedAt, now, urgent)` — no pairing
state, no peer identity enters it. It is consulted on a peripheral **already associated with a `user_id`**
(`latestPeripheralIdByUserId[userId]` / the candidate list), and iOS never derives identity from the OS bond:
identity comes from the **IDENTITY characteristic read** and `IdentityCodec.decode`
(`LinkUpBLEManager.swift:1087-1100`), i.e. the same verified path the RANGE binder work hardened. `CBError 14` means
the OS pairing is *gone*, so a retry connects with **less** ambient trust than before, and identity is re-read and
re-validated on every connection. No path bypasses verification, no peer is added, and the gate cannot reach another
phone's handle.

## 4. Bounded, and does it back off when the peer is gone? — Yes per window, one open nit across windows

- Nothing urgent ⇒ the 60 s backoff is untouched (`testFullBackoffReturnsWhenTheUrgentWindowLapses`: blocked at
  10 s and 59.9 s, open at exactly 60 s). A crowd with no ACK need pays **nothing new**.
- A peer that is genuinely **out of range** never enters this path at all: only `CBError 14` arms it, and an absent
  peer fails differently; those attempts are bounded by the 10 s watchdog.
- **Nit 2 (red test attached):** each failed retry **re-arms** the 60 s window, so a peer stuck in permanent
  `stale_bond` *and* a delivery that stays urgent is retried every 3 s indefinitely — simulated:
  **199 attempts in 10 minutes** (`testExpectedFailure_UrgentRetriesAreNotCappedPerFailure`, the one failing test on
  my branch). The field log saw 33 stale_bond failures vs 12 good connects, so this is a real state, just not a
  frequent one. Fix: count attempts per failure, allow 3, then hold the full 60 s.

## 5. The mutual-scan fallback — untouched, by scope and by construction

`git show --stat 9b14579` = `LinkUpBLEManager.swift`, `StaleBondBackoffTests.swift`, plus **comment-only** edits to
`AppState.swift` (the r2 invariant) and `RelayEngine.kt` (the r2 hop-0 note). No `PairingEngine`, no `scanDecision`,
no QR, no crossed-scan code — the tie-break cannot be influenced by a transport timer, which
`testGateIsPairingStateAgnostic` also pins. The mutual path only gains the same connect permission.

## 6. Change list

1. **[nit, 3 lines]** schedule the pass when the gate refuses inside an urgent window, so the first attempt is
   bounded at +3 s rather than "next advert".
2. **[nit]** cap urgent stale-bond retries per failure (3, then the full 60 s); the red test measures today's 199.

Neither blocks the demo: the observed failure window is fully covered, and both nits live in corner cases
(failure <3 s before the REQ; a permanently stale-bonded peer with an endlessly re-armed urgent window).

## Not verified here

`didReceiveWrite`/connect timing on a device (no CoreBluetooth on Linux — the ordering claims are source reading
plus `swiftc -parse`), any two-phone run, any Release build. The gate arithmetic above **is** executed.
