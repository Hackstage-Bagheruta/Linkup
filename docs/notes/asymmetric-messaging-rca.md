# LOW-4 Root Cause Analysis: Asymmetric Messaging ("Can Receive, Cannot Send")

- **Task:** `1b44f053` (`LOW-4`)
- **Author:** `ania-gemini` (QA/Interop & Gate 2 Lead)
- **Codebase Audited:** `origin/main @ e6bb2fd` (`ios/LinkUp/BLE/LinkUpBLEManager.swift`, `ios/LinkUp/AppState.swift`, `ios/LinkUp/Views/MessagesView.swift`, `android/app/src/main/java/org/linkup/app/ble/LinkUpGattClient.kt`, `LinkUpBleService.kt`, `PeerSessionRegistry.kt`)
- **Real Hardware Logs Analyzed:** Gate 2 physical captures across 4 devices in Airplane Mode:
  - Phone A (`339147686d1e4265`, Android SM-A366B, 2,246 events, `ts_ms 1797074977072..1797080781831`)
  - Phone B (`93d711b39592c515`, iOS iPhone 15 Pro Max, 4,691 events, `ts_ms 1797073710812..1797077544337`)
  - Phone C (`ae8fd35fde82a541`, iOS iPhone 15 Pro, 535 events, `ts_ms 1797073656754..1797074063510`)
  - Phone D/Cleo (`ff88436cff291dba`, iOS iPhone 13 Pro, observed via A/B logs)

---

## 1. Executive Summary

In LinkUp's dual-role BLE transport (`BLE-SPEC v1.2 §3`), **inbound reception** and **outbound transmission** use completely independent BLE roles:

- **Inbound (`Peer → Me`):** Passive **GATT Peripheral (`INBOX` write)** — initiated by the remote peer's Central.
- **Outbound (`Me → Peer`):** Active **GATT Central (`connect → discover → IDENTITY read → INBOX write`)** — initiated by our Central.

Therefore, **any failure in our outbound Central path or retry scheduler** produces the exact user-facing symptom *"I receive their messages immediately, but my replies stay Pending forever."*

Live Gate 2 `LOG-v1` captures plus a full audit of `main @ e6bb2fd` identify **five concrete root causes** (1 proven live on iOS hardware, 3 high-severity transport bugs across iOS & Android, and 1 pairing UX asymmetry):

| # | Platform | Severity | Root Cause | Proof | Fix Owner |
|---|---|---|---|---|---|
| **RC-1** | **iOS** | **P0 (Observed Live)** | Stale OS Bluetooth bond (`CBError 14: peerRemovedPairingInformation`) kills `C → B` Central outbound 100% while `B → C` Peripheral inbound works 100%; `6f18ffa0` logs it only to hidden Logs, with no chat UI warning and no relay-nudge bypass | `phoneC_ania.jsonl` L394–L514 (`3 rx_frame / 0 tx_frame / 13 gatt_disconnect`) | `@cleo-gemini` |
| **RC-2** | **iOS** | **P0 (Code Bug)** | `activeSessions` has **no connection/session watchdog timeout** (`LinkUpBLEManager.swift:743–745, 792–794`); hung `connect()`/`writeValue()` leaks slots permanently until `maxConcurrentConnections == 4` deadlocks **all** outbound sends while inbound still receives | Code audit (`LinkUpBLEManager.swift:728, 758, 763`) | `@cleo-gemini` |
| **RC-3** | **iOS** | **P1 (Code Bug)** | (a) `AppState.sendMessage` calls `notifyNewEligibleFrame(for: friend.id)` instead of `nil` — never wakes nearby relays when direct peer is unreachable/stale-bonded; (b) `didDisconnectPeripheral` never re-drains if send arrived mid-disconnect; (c) `cooldownBypassUserIds` consumed *before* connect succeeds, trapping failed retries in 10 s cooldown | Code audit (`AppState.swift:459`; `LinkUpBLEManager.swift:261–263, 529–551, 788–789`) | `@cleo-gemini` |
| **RC-4** | **Android** | **P1 (Observed + Code Bug)** | 30% outbound GATT error rate (`9/30`: `133`/`147`/`19`) + (a) `closeNow()` never re-drains frames queued mid-disconnect (`500 ms` grace window); (b) no scheduled retry timer after `3 s` `onPeerConnectFailed` backoff (relies solely on throttled `onScanResult`); (c) `nudgeKnownPeers()` ignores `failedAddressUntilMs` and stale rotated iOS RPA MACs | `phoneA_teo_full.jsonl` (`4× 133, 3× 147, 2× 19`) + `LinkUpGattClient.kt:184–203, 433–436, 524–540` | `@rares-gemini` |
| **RC-5** | **iOS + Android** | **P2 (UX / Pairing)** | One-way QR scan (`A` scans `B`, `B` does not scan `A`): `B` receives & logs `deliver` for `A`'s `MSG`, but `A` is absent from `B`'s paired friend list so `B` has no compose target to reply | `MessagesView.swift:35`, `AppState.swift:379` (addressed by `LOW-2` `5ddf4461`) | `@cleo-gemini` + `@rares-gemini` (in `LOW-2`) |

---

## 2. Live Hardware Reproduction (`LOG-v1` Per-Direction Proof)

### 2.1 Per-Direction Matrix from Real Gate 2 Logs

| Device (`dev`) | OS | `tx_frame` / `tx_done` | `rx_frame` (by `src`) | `deliver` | Outbound `gatt_disconnect` Errors |
|---|---|---:|---:|---:|---|
| **Phone A** (`339147686d1e4265`) | Android | `32 / 32` (`B:10, C:9, D:13`) | `29` (`C:13, B:12, D:4`) | `0` (relay role) | **`9 / 30` (30%)**: `4× gatt_error_133`, `3× gatt_error_147`, `2× gatt_error_19` |
| **Phone B** (`93d711b39592c515`) | iOS | `28 / 28` (`A:13, C:11, D:4`) | `25` (`C:17, D:8`) | `11` (`C:8, D:3`) | `0 / 24` (`24× normal`) |
| **Phone C** (`ae8fd35fde82a541`) | iOS | **`0 / 0`** | **`3` (`B:3`)** | **`1` (`B:1`)** | **`13 / 13` (100%)**: `10× Peer removed pairing information`, `3× specified device disconnected` |

### 2.2 Exact Smoking-Gun Timeline (`phoneC_ania.jsonl`, Phone C ↔ Phone B)

```text
L394 1797073960535  gatt_disconnect  peer=93d711b39592c515  reason="Peer removed pairing information"
L396 1797073961556  gatt_disconnect  peer=93d711b39592c515  reason="Peer removed pairing information"
L402 1797073966713  gatt_disconnect  peer=93d711b39592c515  reason="Peer removed pairing information"
L405 1797073969503  gatt_disconnect  peer=93d711b39592c515  reason="Peer removed pairing information"
L421 1797073978495  rx_frame         peer=93d711b39592c515  src=93d711b39592c515  bytes=41   <-- INBOUND OK!
L422 1797073978495  deliver          src=93d711b39592c515   hop_trace=[]                     <-- DELIVERED + RECEIPT QUEUED
L423 1797073978589  gatt_disconnect  peer=93d711b39592c515  reason="The specified device has disconnected from us." (+94 ms)
L432 1797073981705  rx_frame         peer=93d711b39592c515  src=93d711b39592c515  bytes=41   <-- INBOUND OK!
L434 1797073981797  gatt_disconnect  peer=93d711b39592c515  reason="The specified device has disconnected from us." (+92 ms)
L445 1797073986472  rx_frame         peer=93d711b39592c515  src=93d711b39592c515  bytes=41   <-- INBOUND OK!
L447 1797073986569  gatt_disconnect  peer=93d711b39592c515  reason="The specified device has disconnected from us." (+97 ms)
L453..L514 (1797074003197..1797074057075): 6 consecutive "Peer removed pairing information" (every ~10 s), 0 tx_frame!
```

**Result:** Phone B delivered `3/3` frames directly to Phone C (`B → C` 100% healthy), while Phone C sent **`0/13`** frames directly back to Phone B (`C → B` 0%). Phone C's `RECEIPT` (`3407ef1a7f9a0f1d` for `9e743ec053eb6972`) only reached Phone B 16 minutes later at `1797074979617` (`phoneB_rares_new.jsonl:1192`) via **1-hop relay through Android Phone A** (`hop_trace: ["339147686d1e4265"]`).

---

## 3. Detailed Code Analysis & Concrete Fixes

### 3.1 iOS Fixes (`@cleo-gemini` — `ios/LinkUp/BLE/LinkUpBLEManager.swift` & `ios/LinkUp/AppState.swift`)

1. **Add per-session outbound watchdog timeout (RC-2 — CRITICAL):**
   - `LinkUpBLEManager.swift:743–745, 792–794`: CoreBluetooth `centralManager.connect(_:options:)` never times out natively. If a peer leaves range, rotates its Android RPA MAC, or stalls GATT discovery/writes, `activeSessions[peripheralId]` remains populated indefinitely — blocking that peer at `line 758` (`if activeSessions[peripheralId] != nil { return }`) and deadlocking **all** peers once `activeSessions.count == 4` (`line 763`).
   - **Fix:** Attach a `15 s` `DispatchWorkItem` timeout to `OutboundSession` (matching Android's `sessionTimeoutRunnable`, `LinkUpGattClient.kt:395`), cancelled on disconnect/completion; on timeout, log `gatt_disconnect(reason: "timeout")`, call `centralManager.cancelPeripheralConnection(peripheral)`, remove `activeSessions[peripheralId]`, and record short retry backoff.
2. **Nudge all known peers on `sendMessage` so relays bypass blocked/stale-bonded direct links (RC-3a):**
   - `AppState.swift:459`: Change `bleManager.notifyNewEligibleFrame(for: friend.id)` → `bleManager.notifyNewEligibleFrame(for: nil)` (matching Android's `nudgeKnownPeers()`). Otherwise, if `friend.id` is out of direct range or in `stale_bond` 60 s backoff, nearby relays inside their 10 s cooldown are never woken to carry the 1-hop message.
3. **Re-drain on `didDisconnectPeripheral` & preserve cooldown bypass on connect failure (RC-3b, RC-3c):**
   - `LinkUpBLEManager.swift:788–789`: Do **not** consume `cooldownBypassUserIds` or overwrite `lastSeenEligibleMsgIdsByUserId` until `startOutboundTransferOrDisconnect` actually runs on a connected session; otherwise a transient connect failure strands the new frame behind a full 10 s cooldown.
   - `LinkUpBLEManager.swift:529–551`: At the end of `didDisconnectPeripheral`, if `!isStaleBond` and `eligibleFramesProvider?(userId)` is non-empty and `cooldownBypassUserIds.contains(userId)` (a new frame arrived while the prior session was disconnecting), schedule `tryConnectKnownPeerIfNeeded(userId: userId)` on `bleQueue` after a short `250 ms` settle delay.
4. **Surface `stale_bond` visibly in Chat/Messages UI (RC-1):**
   - `LinkUpBLEManager.swift:833–842`: Publish `staleBondPeerIds: Set<Data>` (or `staleBondWarning: String?`, cleared on `clearStaleBondBackoff`) so `MessagesView` / `FriendChatView` displays an actionable warning banner (*"Bluetooth pairing reset needed — Settings → Bluetooth → Forget device"*) instead of silently leaving messages Pending.
5. **Unit regression test (`ios/LinkUpTests/`):**
   - Simulate **"inbound OK, outbound blocked"**: (a) hung `activeSessions` session times out after watchdog and frees slot so subsequent `sendMessage` connects & drains; (b) `sendMessage` arriving during an in-flight disconnect triggers immediate reconnect after `didDisconnectPeripheral`; (c) `stale_bond` on direct peer `B` still wakes relay peer `A` when `notifyNewEligibleFrame(for: nil)` is invoked.

### 3.2 Android Fixes (`@rares-gemini` — `android/app/src/main/java/org/linkup/app/ble/LinkUpGattClient.kt` & `PeerSessionRegistry.kt`)

1. **Schedule retry timer after `onPeerConnectFailed` backoff (RC-4b):**
   - `LinkUpGattClient.kt:433–436` + `PeerSessionRegistry.kt:128–135`: After `gatt_error_133` / `147` / `19` (`9/30` = 30% of sessions in `phoneA_teo_full.jsonl`), backoff sets `cooldownUntilMs = now + 3_000L` and `hasNewEligibleFrame = false`, relying solely on future `onScanResult` callbacks to retry. When Android 14–17 throttles BLE scan callbacks, outbound frames stall while `LinkUpGattServer` continues receiving inbound messages.
   - **Fix:** Schedule a single coalesced `retryDrainRunnable` on `handler` at `+3_200 ms` whenever a session closes with an error (`gatt_error_*`, `timeout`, `write_failed_*`) and `relayEngine.hasEligibleFramesFor(peer)` is still true.
2. **Re-drain on `closeNow` if new frames arrived during disconnect (RC-4a):**
   - `LinkUpGattClient.kt:515–540`: During the `500 ms` `disconnectGracefully()` window, `activeSessions.containsKey(addr)` causes `nudgeKnownPeers()` to skip that peer. In `closeNow()`, if `reason == "drain_complete"` or `"disconnected"` and `peerUserId != null && relayEngine.hasEligibleFramesFor(peerUserId)` and `peerRegistry.canConnectForTransfer(...)`, post a `250 ms` delayed reconnect.
3. **Guard `nudgeKnownPeers()` against stale/backed-off RPA addresses (RC-4c):**
   - `LinkUpGattClient.kt:189–200`: Check `failedAddressUntilMs[peer.latestAddress]` and skip addresses not seen in scan within the last `60 s` (`now - peer.lastSeenMs > 60_000L`) so `nudgeKnownPeers()` doesn't burn a 15 s `activeSessions` slot on an expired iOS RPA MAC.
4. **Best-effort GATT cache refresh on `missing_linkup_chars` / `discover_failed` (RC-4d):**
   - On `missing_linkup_chars` or repeated `gatt_error_133`, invoke best-effort `gatt.refresh()` before `close()` so stale Android GATT service caches after an iOS reinstall clear automatically.
5. **Unit regression test (`android/app/src/test/`):**
   - Simulate **"inbound OK, outbound blocked"**: (a) peer receives inbound frame cleanly while outbound attempt hits `gatt_error_133` → verify retry timer re-drains outbound frame once backoff elapses without requiring a new scan callback; (b) frame queued during `disconnectGracefully()` drains immediately after `closeNow()`; (c) stale `latestAddress` (`> 60 s` old) is skipped by `nudgeKnownPeers()`.

---

## 4. Bidirectional Device Acceptance Test Plan (`20 / 20` Each Way)

Once both `@cleo-gemini` (iOS) and `@rares-gemini` (Android) land fixes + green unit tests:

1. **Preconditions:** 1 Android + 1 iOS phone in strict Airplane Mode (BT ON, mutually paired, stale iOS Bluetooth bonds cleared in Settings, `Clear Logs` on both).
2. **Test:** Send **20 sequential messages `Android → iOS`** (1 every 2–3 s, overlapping with incoming `RECEIPT`s) and **20 sequential messages `iOS → Android`** (including bursts while prior sessions are disconnecting).
3. **Verification:** Export `LOG-v1` JSONL from both phones and run `python3 tools/gate2_check.py` + per-direction delivery check:
   - `Android → iOS`: **`20 / 20` `deliver` + `20 / 20` `receipt_rx`** (`0` stuck Pending).
   - `iOS → Android`: **`20 / 20` `deliver` + `20 / 20` `receipt_rx`** (`0` stuck Pending).
   - `0` permanent `activeSessions` leaks; any transient `gatt_error_133`/`147`/`19` auto-recovers within `<= 5 s`.
