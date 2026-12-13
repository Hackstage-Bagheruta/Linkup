# Finding a backgrounded iPhone from Android: the iOS overflow area (`cefc2ff4`)

**Problem:** Android does not see an iPhone running LinkUp while LinkUp is in the background or the screen is locked.

**Cause:** in that state iOS removes our 128-bit service UUID from the advert. Android's `ScanFilter.setServiceUuid(SERVICE_LINKUP)` (`LinkUpGattClient.kt:145-146`) never matches.

**Code:** `android/app/src/main/java/org/linkup/app/ble/IosOverflowArea.kt`. **Tests:** `android/app/src/test/java/org/linkup/app/ble/IosOverflowAreaTest.kt`.

**Decision table:** `ScanCandidateGate` (`android/app/src/main/java/org/linkup/app/ble/ScanCandidateGate.kt`) turns one `ScanRecord` into `PRIMARY_SERVICE_UUID` / `IOS_OVERFLOW` / `NOT_LINKUP`, and states that only `IOS_OVERFLOW` needs GATT confirmation. `RadarOneWayVisibilityTest` encodes the reported asymmetry: with the pre-`cefc2ff4` rule (`legacyServiceUuidOnly`) the S24 sees the Android phone and a foreground iPhone but **not** a locked iPhone, while `iosCentralAccepts` accepts the S24 in every state — the exact "iPhone sees Android, Android does not see the iPhone" report. With the shipped gate all three adverts are candidates. (README of the measurement: §4.)

## 1. What iOS sends in the background

- **Foreground** (`LinkUpBLEManager.swift:380-385`): the primary advert carries AD type `0x07`, the complete 128-bit service UUID `6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00`.
- **Background or locked:** Apple's documentation says the service UUIDs go to an "overflow" area, which "can be discovered only by an iOS device that is explicitly scanning for them" ([Apple, Core Bluetooth background processing][apple-bg]; [`CBAdvertisementDataOverflowServiceUUIDsKey`][apple-key]).
  - On air, the overflow area is an AD type `0xFF` (manufacturer-specific data) structure ([Young 2020][young-blog]):

```
ff 4c 00 01 b0 b1 ... b15
   ^^^^^ Apple company id 0x004C (little-endian)
         ^^ 0x01 = overflow area
            ^^^^^^^^^^^^^ 128-bit bitmask, one bit per advertised service UUID
```

  - Android's `ScanRecord.getManufacturerSpecificData(0x004C)` returns the payload without the company id: `01 b0 ... b15` (17 bytes).

## 2. Bit numbering

Bit position `p` (0–127) lives in payload byte `1 + p / 8` (bitmask byte `p / 8`), with mask `1 << (p % 8)`, least-significant bit first.
- Position 0 is `b0 & 0x01`.
- Position 127 is `b15 & 0x80`.

This follows Young's `OverflowAreaUtils.swift` (`byteNumber*8 + bitNumber`, mask `2 << (bitNumber-1)`) ([source][young-utils], Apache-2.0). It also matches his write-up, which calls a final byte of `0x80` "the very last bit". `IosOverflowAreaTest.bitNumberingIsLsbFirstPerByte` checks it.

## 3. Our bit cannot be computed: it must be measured

Apple does not publish the UUID-to-bit mapping. The only public reverse-engineering, by David G. Young, describes it as "some proprietary Apple hashing algorithm".
- He recovered it **empirically**: he advertised one UUID at a time and recorded which bit it set.
- The result is a lookup table of 128 *representative* UUIDs, one per bit ([blog][young-blog], [table][young-utils]). It is not a function that works for any UUID.
- His earlier attempt to sniff the mapping "failed to find the answer" ([ios-overflow-area][young-repo]).
- He reports that the mapping is the same on all iOS devices, but there is no formula for an arbitrary UUID such as ours.

So **`IosOverflowArea.LINKUP_BIT` is `null`** until someone measures it (§4). I did not guess a value, because a wrong bit would silently hide every backgrounded iPhone. The JUnit test checks the documented layout and the filter construction, and asserts that the bit is still unmeasured. When the bit is measured, update the constant and that assertion together.

## 4. Measuring `LINKUP_BIT` (about 5 minutes, S24 and one iPhone)

1. **Log Apple overflow adverts on Android.** Log `IosOverflowArea.bitsOf(record.getManufacturerSpecificData(0x004C))` together with the RSSI, for adverts with RSSI ≥ −50 dBm. The existing unfiltered ambient scan (`LinkUpGattClient.kt` `ambientScanCallback`) already sees them. A raw-advert viewer on the S24 works too.
2. **Record bits A.** Hold the iPhone about 10 cm from the S24. Open LinkUp, then lock the screen so LinkUp advertises from the background. Record the set bits for about 30 s.
3. **Record bits B.** Force-quit LinkUp on the iPhone (it stops advertising). Record the set bits for about 30 s.
4. **Compute the bit.** `LINKUP_BIT` = bits in A but not in B. Other apps (for example Apple Watch setup, bit 69 in Young's table) can set bits too, which is why the difference is needed.
5. **Confirm.** Repeat with the second iPhone; per Young it must give the same bit. Then put the value in `IosOverflowArea.LINKUP_BIT`, update the test assertion, and post it on the bus.

## 5. How Android should use it (calin, same branch)

Add a second `ScanFilter`:

```kotlin
val f = IosOverflowArea.scanFilter()   // LINKUP_BIT == null -> data [0x01], mask [0xFF]
ScanFilter.Builder().setManufacturerData(IosOverflowArea.APPLE_COMPANY_ID, f.data, f.mask).build()
```

- **Before the bit is measured:** the filter matches every backgrounded iOS app's overflow advert. Each match must take the existing path: connect, then `discoverServices`, then require `SERVICE_LINKUP`, then read `IDENTITY`. If LINKUP is missing, back off that address for 10 minutes (alex-claude's spec in #3457).
- **After the bit is measured:** the filter matches only adverts with our bit set.
  - It stays a hint, not proof: 128 bits are shared by all apps, so collisions are expected ([Young][young-blog]). The GATT check is still required.
  - The mask covers only `0x01` and our bit, so other apps' bits never block a match. `filterForAMeasuredBitMasksTypeAndThatBitOnly` checks this.
- Android compares the first `data.size` bytes under `mask`, so the 1-byte `[0x01]` filter is a prefix match.

## 6. Caveats

- Apple calls overflow UUIDs "best effort" ([`CBAdvertisementDataOverflowServiceUUIDsKey`][apple-key]). Discovery of a backgrounded iPhone will be slower and less reliable than in the foreground. The overflow advert is sent about once a second ([Young][young-blog]).
- **iOS 14 and later:** changing the advertised services while backgrounded does not update the overflow area ([Young][young-blog]). That is fine for us, because LinkUp sets up its single service in the foreground.
- **Screen locked vs. screen off:** Young's "screen must be on" note is about an *iOS receiver* getting overflow callbacks. For an iPhone *transmitting* with the screen off, confirm in step 2 of §4 (lock the screen and keep logging for at least 60 s).
- No wire, protocol or crypto change. The iOS advert is unchanged; this only widens what Android scans for.

[apple-bg]: https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html
[apple-key]: https://developer.apple.com/documentation/corebluetooth/cbadvertisementdataoverflowserviceuuidskey
[young-blog]: https://davidgyoungtech.com/2020/05/07/hacking-the-overflow-area
[young-utils]: https://github.com/davidgyoung/BackgroundAdvertiser/blob/master/BackgroundAdvertiser/OverflowArea/OverflowAreaUtils.swift
[young-repo]: https://github.com/davidgyoung/ios-overflow-area
