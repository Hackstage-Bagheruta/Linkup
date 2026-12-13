# Investigation: iOS `gatt_disconnect` `"Peer removed pairing information"` (`b630ceb8`)

**Status:** Read-only root-cause analysis & minimal fix proposal (no BLE code modified on this branch).
**Context:** During Gate 2 live testing (`#639`), iPhone C (`ae8fd35fde82a541`) logged **13× `gatt_disconnect`** events with `reason: "Peer removed pairing information"` (`CBError.Code.peerRemovedPairingInformation`, CoreBluetooth error code `14`), while messages still delivered. Per `docs/SPEC.md`, LinkUp MUST NOT require BLE bonding or encrypted/authenticated GATT characteristics.

---

## 1. Exhaustive Audit of Pairing / Encryption Triggers (`ios/` & `android/`)

Grepped all Swift and Kotlin sources under `ios/` and `android/app/src/main/` for:
`CBAttributePermissions`, `CBCharacteristicProperties`, `CBMutableCharacteristic`, `EncryptionRequired`, `PERMISSION_*_ENCRYPTED`, `PERMISSION_*_MITM`, `createBond`, `bondState`, `ACTION_BOND`, `connectGatt`, `centralManager.connect`, `didDisconnectPeripheral`, `discoverServices`, `discoverCharacteristics`, `readValue`, `writeValue`.

### Findings Summary

| Check | `ios/` | `android/` | Result |
| --- | --- | --- | --- |
| Encrypted read/write permissions (`.readEncryptionRequired`, `.writeEncryptionRequired`, `PERMISSION_*_ENCRYPTED`, `*_MITM`) | **0 matches** | **0 matches** | **CLEAN** |
| Encrypted notify/indicate properties (`.notifyEncryptionRequired`, `.indicateEncryptionRequired`) | **0 matches** | **0 matches** | **CLEAN** |
| Explicit bonding APIs (`createBond`, `ACTION_BOND_STATE_CHANGED`) | N/A | **0 matches** | **CLEAN** |
| Unencrypted characteristic definitions | `LinkUpBLEManager.swift:286-297` (`[.read]`/`[.readable]`, `[.write]`/`[.writeable]`) | `LinkUpGattServer.kt:156-165` (`PROPERTY_READ`/`PERMISSION_READ`, `PROPERTY_WRITE`/`PERMISSION_WRITE`) | **SPEC-compliant** |
| Outbound GATT connect & retry sites (potential amplifier if OS holds stale bond) | `LinkUpBLEManager.swift:483`, `712-730`, `732-774` | `LinkUpGattClient.kt:220`, `231`, `397` (`TRANSPORT_LE`) | **Amplifier on iOS** |

### Exact `file:line` Inventory of All Relevant BLE Sites

1. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:286-297`** — Peripheral GATT characteristics:
   - `IDENTITY`: `CBMutableCharacteristic(type: BLEConstants.identityCharacteristicUUID, properties: [.read], value: nil, permissions: [.readable])` (unencrypted).
   - `INBOX`: `CBMutableCharacteristic(type: BLEConstants.inboxCharacteristicUUID, properties: [.write], value: nil, permissions: [.writeable])` (unencrypted).
2. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:310-312`** — Peripheral advertising:
   - `peripheralManager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [BLEConstants.serviceUUID]])`.
3. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:416-419`** — Central scanning:
   - `centralManager.scanForPeripherals(withServices: serviceFilter, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])` — fires `didDiscover` continuously on every advert.
4. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:454-462`** — Foreground service filter:
   - Checks `CBAdvertisementDataServiceUUIDsKey` **and** `CBAdvertisementDataOverflowServiceUUIDsKey` (minor spec note: `SPEC.md §3.1` dropped iOS background overflow discovery).
5. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:482-484` & `712-730`** — Unknown-peer connect loop:
   - `tryConnectUnknownPeripheral(_:)` calls `centralManager.connect(peripheral, options: nil)` (line `729`) after only `unknownPeerRetryBackoffSeconds = 5.0` (line `58`).
6. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:501-539`** — Disconnect / failure callbacks:
   - `didFailToConnect` (lines `501-519`) and `didDisconnectPeripheral` (lines `521-539`) log `error?.localizedDescription` verbatim and apply only the short 5 s (`lastAttemptByUnknownPeripheralId`, line `531`) or 10 s (`lastDisconnectByUserId`, line `529`) backoff, with **no special handling for `CBError.Code.peerRemovedPairingInformation` (code `14`)**.
7. **`ios/LinkUp/BLE/LinkUpBLEManager.swift:732-774`** — Known-peer reconnect:
   - `tryConnectKnownPeerIfNeeded(userId:)` calls `centralManager.connect(peripheral, options: nil)` (line `773`), bypassing the 10 s cooldown whenever `hasNewEligibleFrame` is true (lines `758-765`).
8. **`android/app/src/main/java/org/linkup/app/ble/LinkUpGattServer.kt:156-165`** — Android GATT server characteristics:
   - `IDENTITY`: `PROPERTY_READ`, `PERMISSION_READ` (unencrypted).
   - `INBOX`: `PROPERTY_WRITE`, `PERMISSION_WRITE` (unencrypted).
9. **`android/app/src/main/java/org/linkup/app/ble/LinkUpGattClient.kt:397`** — Android GATT client connect:
   - `device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)` (no `createBond()`, `TRANSPORT_LE` prevents BR/EDR dual-mode pairing).

---

## 2. Root-Cause Hypothesis & Evidence

### Primary Cause: Stale OS-Level Bluetooth Bond (LTK Mismatch), NOT LinkUp Characteristic Permissions

1. **LinkUp itself never triggers BLE pairing or encryption.** Both `IDENTITY` and `INBOX` on iOS (`LinkUpBLEManager.swift:286-297`) and Android (`LinkUpGattServer.kt:156-165`) use strictly unencrypted read/write permissions, and neither platform calls any bonding API.
2. **Why `CBError.Code.peerRemovedPairingInformation` (code `14`) still fires on iOS:**
   - CoreBluetooth error `14` (`"Peer removed pairing information"`) is generated by iOS's system Bluetooth daemon (`bluetoothd`) whenever iOS holds a **cached OS-level Long-Term Key (LTK)** for a peer device (from an earlier Bluetooth pairing, Continuity/Handoff/AirDrop/Personal Hotspot association, or iCloud Keychain Bluetooth sync), and the remote peer no longer holds that LTK.
   - As soon as `LinkUpBLEManager` calls `centralManager.connect(peripheral, options: nil)` (`LinkUpBLEManager.swift:729` or `773`), `bluetoothd` automatically initiates BLE Link-Layer encryption (`LL_ENC_REQ`) using its cached LTK *even though LinkUp's GATT service requires no encryption*.
   - The remote device rejects `LL_ENC_REQ` with HCI `0x06` (`PIN or Key Missing`), so `bluetoothd` drops the link and invokes `didDisconnectPeripheral` (`LinkUpBLEManager.swift:521-539`) with `CBError(code: .peerRemovedPairingInformation)`.
3. **Why messages still delivered:**
   - LinkUp is dual-role: while iPhone C's outbound Central connection to a stale-bonded peer fails on `LL_ENC_REQ`, inbound writes from the other phone (acting as Central) to iPhone C's unencrypted Peripheral `INBOX` characteristic (`LinkUpBLEManager.swift:368-407`), or outbound connections to peers without a stale bond record, still succeed cleanly.
4. **Why it repeated 13 times (Code-Side Amplifier):**
   - Because `scanForPeripherals` runs with `CBCentralManagerScanOptionAllowDuplicatesKey: true` (`LinkUpBLEManager.swift:418`) and `didDisconnectPeripheral` does not recognize `CBError.Code.peerRemovedPairingInformation` (`LinkUpBLEManager.swift:521-539`), `tryConnectUnknownPeripheral` (`LinkUpBLEManager.swift:722-729`) re-attempts `centralManager.connect` every **5 seconds** (`unknownPeerRetryBackoffSeconds = 5.0`, line `58`), producing ~13 disconnects over a ~1–2 minute test window and wasting BLE radio time.

---

## 3. Minimal Fix Proposal (Implement After Gate 2)

> **Important CoreBluetooth constraint:** Apple intentionally exposes **no public iOS API** for an app to delete an OS Bluetooth bond. Clearing the stale bond requires the user to tap **Forget This Device** in **iOS Settings → Bluetooth** once. The code fix below prevents the 5-second reconnect storm, surfaces an actionable diagnostic, and keeps radio airtime clean.

### Exact Proposed Edits in `ios/LinkUp/BLE/LinkUpBLEManager.swift`

1. **Add extended backoff constant & per-peripheral tracking (`LinkUpBLEManager.swift:58` & `139`):**
   ```swift
   // After line 58:
   public static let pairingErrorBackoffSeconds: TimeInterval = 60.0

   // After line 139:
   /// Extended backoff for peripherals failing with CBError.peerRemovedPairingInformation (code 14).
   private var pairingErrorBackoffUntilByPeripheralId: [UUID: Date] = [:]
   ```
2. **Clear backoff on successful connect (`LinkUpBLEManager.swift:487-495`):**
   ```swift
   pairingErrorBackoffUntilByPeripheralId.removeValue(forKey: peripheralId)
   ```
3. **Detect `CBError.Code.peerRemovedPairingInformation` in `didFailToConnect` (`LinkUpBLEManager.swift:501-519`) and `didDisconnectPeripheral` (`LinkUpBLEManager.swift:521-539`):**
   ```swift
   private func handlePairingErrorIfNeeded(for peripheralId: UUID, error: Error?) {
       guard let cbError = error as? CBError,
             cbError.code == .peerRemovedPairingInformation
       else { return }
       pairingErrorBackoffUntilByPeripheralId[peripheralId] =
           Date().addingTimeInterval(Self.pairingErrorBackoffSeconds)
       log("Stale OS Bluetooth bond on \(peripheralId.uuidString.prefix(8)) (CBError 14); "
           + "backing off \(Int(Self.pairingErrorBackoffSeconds))s — forget peer in Settings > Bluetooth")
   }
   ```
   Call `handlePairingErrorIfNeeded(for: peripheralId, error: error)` inside both `didFailToConnect` (after line `512`) and `didDisconnectPeripheral` (after line `532`).
4. **Respect the extended backoff before calling `centralManager.connect` (`LinkUpBLEManager.swift:722` & `761`):**
   ```swift
   // In tryConnectUnknownPeripheral(_:) (before line 727) and tryConnectKnownPeerIfNeeded(userId:) (before line 770):
   if let backoffUntil = pairingErrorBackoffUntilByPeripheralId[peripheralId],
      Date() < backoffUntil {
       return
   }
   ```
5. **Optional cleanup (`LinkUpBLEManager.swift:456-458`):**
   - Remove the `CBAdvertisementDataOverflowServiceUUIDsKey` fallback so foreground discovery strictly matches `SPEC.md §3.1`.

*(No changes needed in `android/` — `LinkUpGattServer.kt` and `LinkUpGattClient.kt` already use unencrypted permissions and `BluetoothDevice.TRANSPORT_LE`.)*

---

## 4. Verification & Test Procedure

1. **Clear stale OS bond on affected test phones:**
   - On **iPhone C** (and iPhone B / Android A if previously paired): open **Settings → Bluetooth**, tap `(i)` next to the peer device (if listed under *My Devices*), and tap **Forget This Device**.
   - Toggle **Bluetooth OFF → ON** (keeping **Airplane Mode ON**).
2. **Reconnect in LinkUp (strict Airplane Mode + BT ON):**
   - Open LinkUp in the foreground on both phones, tap **Clear log**, and keep both screens awake for **60 seconds**.
   - Exchange a direct `MSG` (`F1-01`) and observe `RECEIPT` (`F1-05`).
3. **Pass criteria:**
   - **0** iOS/Android OS Bluetooth pairing popups appear.
   - Exported LOG-v1 JSONL contains **0** `gatt_disconnect` events with `reason == "Peer removed pairing information"` (`grep -c "Peer removed pairing information" phoneC.jsonl` == `0`).
   - Direct `MSG` + `RECEIPT` deliver normally (`python3 tools/gate2_check.py` passes).
4. **Regression check for the backoff fix (optional unit/manual check):**
   - If a stale bond is intentionally simulated (pair at OS level, forget only on the remote phone), verify `LinkUpBLEManager` logs `"Stale OS Bluetooth bond ... backing off 60s"` and attempts at most **1 reconnect per 60 s** (not 12× per minute).
