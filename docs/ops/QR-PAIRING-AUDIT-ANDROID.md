# QR-PAIRING-AUDIT-ANDROID

Independent parallel check of the Android QR pairing path, produced alongside — not instead
of — alex-claude's fix. **This branch contains analysis and test proposals only: no pairing
implementation was edited, and no competing fix was opened.**

- Repo: `/home/teodor/Documents/Projects/linkup/LinkUp`
- Branch: `qr-audit-android` (worktree `~/.cache/wt-qraudit`), based on `b6531f2`
- Lane limits honoured: no Gradle, no build, no push to main, no deploy, no removal work.

### What was actually executed vs. reasoned

| Activity | Status |
|---|---|
| Static read of the whole pairing path | done |
| `node docs/ops/qr-parity-probe.mjs` (ports both platform codecs, diffs them) | **run** — output in §5 |
| `node docs/ops/qr-parity-probe.mjs --check` (fixture drift gate) | **run** — output in §5 |
| `python3 fixtures/test_qr_vectors.py` (8 vector assertions) | **run** — output in §5 |
| `javap` on `com.google.zxing:core:3.5.3` to settle two ZXing hypotheses | **run** — §4 |
| The two proposed Kotlin test files | **NOT compiled** — Gradle lane held by another agent |
| Anything needing a camera, a real phone, or two phones | **NOT tested** — §6 |

---

## 0. Status against current main (added after `fix/qr-pairing` merged)

This audit was written against **`b6531f2`**. While it was in flight, alex-claude's
`fix/qr-pairing` (`e990254`) merged to main, and main is now **`1bcc4bf`**. I re-checked
every finding against `origin/main` rather than leave a stale report:

| Finding | Status on `origin/main` 1bcc4bf | Evidence |
|---|---|---|
| **F-01** pairing not persisted | **FIXED** | `PeerSessionRegistry` now takes `friendStore` and replays it in `init`; wired as `PairedFriendStore(File(filesDir, "friends/paired_v1.dat"))` at `LinkUpBleService.kt:590-591` |
| **F-02** self-pair | **FIXED** | `importQrUri` now routes through `QrScanPolicy.decide(p, ownUserId)` with a `ReleaseWording.OWN_QR_CODE` refusal (`LinkUpBleService.kt:2079+`) |
| **F-03** double `openCamera` on permission grant | **FIXED** | in-flight guard, `QrScanActivity.kt:60` ("QR-PAIR-FIX: true from `openCamera()` until the device is closed") |
| **F-04** silent `onConfigureFailed` | **FIXED** | now sets `ReleaseWording.SCAN_QR_CAMERA_FAILED` (`QrScanActivity.kt:413-415`) |
| **F-05** 480 px QR clipped | **FIXED** | `MainActivity` grew a `dp()` helper and clamps: `minOf(dp(280), widthPixels - dp(110)).coerceAtLeast(dp(210))` (`MainActivity.kt:195,199`) |
| **F-07** whitespace-only name | **STILL LIVE** | `QrPayloadCodec.kt:144` still `name.isBlank()`; iOS still only `!isEmpty` |
| **F-08** astral rune → `??` | **STILL LIVE** | `QrPayloadCodec.kt:255` still `ch.toString().toByteArray(Charsets.UTF_8)` — unchanged |
| **F-10** `kid=+5` accepted | **STILL LIVE** | `QrPayloadCodec.kt:191` still `kidStr.toIntOrNull()` |
| **F-12** QR never re-rendered | **STILL LIVE** | `MainActivity.kt:2428-2429` still assigns `lastQrUriRendered` before the render attempt |
| F-06, F-09, F-11, F-13 | unchanged / refuted | — |

So alex's fix independently landed the same mechanisms this audit ranked 1–5, plus the
crossed-scan/SAS work; **four payload/UI defects survive on main** (F-07, F-08, F-10, F-12),
and `fixtures/qr-v1.json` + the probe are the regression gate for three of them.

One consequence for §1 below: **§8.1 is no longer v=1-only**. Main emits `v=2`
(`QrPayloadCodec.kt:84-87`) carrying `&pk=` (X25519), `&ik=` (Ed25519) and `&t=` (16-byte
token) as unpadded base64url, and still emits `v=1` from `encodeFriendPair`
(`QrPayloadCodec.kt:66`). The `v=1` path quoted in §1 is intact and is what the payload
findings still apply to.

---

## 1. The path, traced with file:line

```
MainActivity "Scan QR with Camera (Offline)"  MainActivity.kt:543-550
  └─ startActivityForResult(QrScanActivity, REQ_QR_SCAN=102)      MainActivity.kt:548
       └─ QrScanActivity.onCreate  builds TextureView + hint + Cancel   QrScanActivity.kt:60-105
            └─ onResume  permission check, openCamera                QrScanActivity.kt:107-119
                 └─ Camera2 ImageReader 640x480 YUV_420_888          QrScanActivity.kt:161
                      └─ ZXing MultiFormatReader.decodeWithState     QrScanActivity.kt:181-187
                           └─ setResult(RESULT_OK, EXTRA_QR_URI)     QrScanActivity.kt:191-194
  └─ onActivityResult -> uri.trim() -> bleService.importQrUri(uri)   MainActivity.kt:179-188
       └─ LinkUpBleService.importQrUri                               LinkUpBleService.kt:275-297
            └─ QrPayloadCodec.parse                                  QrPayloadCodec.kt:43-68
                 └─ FriendPair -> peerRegistry.pairFriend(...)       LinkUpBleService.kt:282-287
                      └─ PeerSessionRegistry.pairedFriends[uid]=name PeerSessionRegistry.kt:157-160
```

**QR library: ZXing core 3.5.3, bundled. There is no ML Kit and no Play Services dependency.**

`android/app/build.gradle.kts:42-48`:

```kotlin
dependencies {
    implementation("org.bouncycastle:bcprov-jdk18on:1.79")
    implementation("com.google.zxing:core:3.5.3")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
```

`QrScanActivity.kt:34-38` states the intent, and the dependency list backs it:

```kotlin
/**
 * Pure offline Camera2 + ZXing core QR scanner for linkup://pair and linkup://org URIs.
 * Zero AndroidX, zero Play Services, zero ML, works 100% in Airplane Mode.
 */
class QrScanActivity : Activity() {
```

### The parsing code, quoted

**Android** — `QrPayloadCodec.kt:43-68` (scheme/host/version) and `:70-90` (pair):

```kotlin
fun parse(uri: String): QrParseResult {
    val trimmed = uri.trim()
    if (!trimmed.startsWith(SCHEME)) {
        return QrParseResult.Error("Unsupported URI scheme (expected linkup://)")
    }
    val rest = trimmed.substring(SCHEME.length)
    val qIdx = rest.indexOf('?')
    if (qIdx <= 0 || qIdx == rest.lastIndex) {
        return QrParseResult.Error("Missing query parameters")
    }
    val host = rest.substring(0, qIdx)
    val query = rest.substring(qIdx + 1)
    val params = parseQuery(query) ?: return QrParseResult.Error("Malformed query parameters")

    val version = params["v"] ?: return QrParseResult.Error("Missing version parameter 'v'")
    if (version != "1") {
        return QrParseResult.Error("Unsupported QR version: v=$version")
    }
    ...
```

```kotlin
private fun parsePair(params: Map<String, String>): QrParseResult {
    val idHex = params["id"] ?: return QrParseResult.Error("Missing 'id'")
    val rawName = params["n"] ?: return QrParseResult.Error("Missing 'n'")
    if (idHex.length != 16 || !HEX_LOWER_REGEX.matches(idHex)) {
        return QrParseResult.Error("Invalid 'id' (expected 16 lowercase hex chars)")
    }
    val userId = Bytes8.fromHex(idHex)
    if (!userId.isValidUserId()) {
        return QrParseResult.Error("Reserved user_id rejected")
    }
    val name = rfc3986Decode(rawName) ?: return QrParseResult.Error("Invalid percent-encoding in 'n'")
    if (name.isBlank()) {
        return QrParseResult.Error("Display name 'n' must not be empty")
    }
    val nameBytes = name.toByteArray(Charsets.UTF_8)
    if (nameBytes.size !in IdentityCodec.MIN_NAME_BYTES..IdentityCodec.MAX_NAME_BYTES) {
        return QrParseResult.Error("Display name UTF-8 length must be 1..32 bytes")
    }
    return QrParseResult.Ok(QrPayload.FriendPair(userId, name))
}
```

**iOS** — `IdentityCodec.swift:196-240`:

```swift
public static func decodeURI(_ uri: String) throws -> QRPayload {
    guard let schemeRange = uri.range(of: "://") else { throw QRPayloadError.invalidURI }
    let scheme = String(uri[..<schemeRange.lowerBound])
    guard scheme == "linkup" else { throw QRPayloadError.unsupportedScheme(scheme) }
    ...
    guard let version = params["v"] else { throw QRPayloadError.missingParameter("v") }
    guard version == "1" else { throw QRPayloadError.unsupportedVersion(version) }
    switch host {
    case "pair":
        guard let idHex = params["id"] else { throw QRPayloadError.missingParameter("id") }
        guard idHex.count == BLEConstants.userIdLength * 2,
              idHex == idHex.lowercased(),
              let userId = Data(hexString: idHex),
              PeerIdentity.isValidUserId(userId) else {
            throw QRPayloadError.invalidParameter("id")
        }
        guard let rawName = params["n"] else { throw QRPayloadError.missingParameter("n") }
        guard let decodedName = rfc3986PercentDecode(rawName),
              !decodedName.isEmpty,
              decodedName.utf8.count <= BLEConstants.maxDisplayNameBytes else {
            throw QRPayloadError.invalidParameter("n")
        }
        return .pair(userId: userId, displayName: decodedName)
```

**Core / spec** — `docs/SPEC.md:234-238`:

```
linkup://pair?v=1&id=<16 hex chars user_id>&n=<display name, percent-encoded UTF-8>

Example: `linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21`. Pairing is mutual: each phone
scans the other's QR (or one scans and the demo pre-pairs the reverse). A paired friend is
`(user_id, name)` stored locally; MSG is only composed to paired friends; relaying does not
require pairing.
```

### The mutual-add path ("LOW-2")

**There is no mutual-add / pair-acknowledgement handshake in this codebase, and no
identifier `LOW-2` anywhere in the repo:**

```
$ grep -rn "LOW-2\|LOW2" . --exclude-dir=.git
(no output)
```

§8.1 makes pairing *mutual by procedure*, not by protocol: each phone scans the other's QR,
and each phone writes its own local record. `importQrUri` (`LinkUpBleService.kt:275-297`)
calls `peerRegistry.pairFriend` for the scanned party only. No BLE frame is emitted, so
pairing works with BLE completely off. This is consistent with the spec but means **a
one-sided scan produces a one-sided pair**, which is finding F-02-adjacent (see F-01: the
side that did scan loses its record on restart, and neither side can tell).

### The friend record written

`PeerSessionRegistry.kt:63` and `:157-160`:

```kotlin
private val pairedFriends = LinkedHashMap<Bytes8, String>()

@Synchronized
fun pairFriend(userId: Bytes8, displayName: String) {
    pairedFriends[userId] = displayName
}
```

That is the entire friend record. See F-01.

### The BLE handoff

There is none at pairing time. The pairing only affects two later reads:
`pairedFriends()` for the chat recipient picker (`MainActivity.kt:255`) and
`PeerSnapshot.isPaired` for the radar filter (`PeerSessionRegistry.kt:186`,
consumed at `MainActivity.kt:229`). BLE transport is started independently in
`MainActivity.onResume` (`MainActivity.kt:157-159`).

---

## 2. Failure-mode table

Severity: **S1** breaks pairing outright, **S2** makes it unreliable/confusing,
**S3** latent or cosmetic. "Likelihood" is my estimate of it being hit on real hardware on
the demo path. **Device** = cannot be settled by reading code or running node.

| # | Failure mode | Mechanism (file:line) | Manual repro | Test status | Sev | Likelihood | Device? |
|---|---|---|---|---|---|---|---|
| **F-01** | **Every QR pairing silently disappears** | `pairedFriends` is an in-memory `LinkedHashMap` (`PeerSessionRegistry.kt:63`); `pairFriend` writes only there (`:157-160`); registry is rebuilt in `LinkUpBleService.onCreate` (`LinkUpBleService.kt:115`) and the service returns `START_STICKY` (`:225`). The only `SharedPreferences` are `linkup_identity` (`LocalIdentityStore.kt:12`) and widget prefs. iOS **does** persist (`AppState.swift:84,100,515-525`, key `linkup.pairedFriends.v1`) | Pair A↔B via QR → confirm both appear in Chat picker → swipe the app away (or `adb shell am force-stop org.linkup.app`) → reopen. Radar says "Paired friends nearby: (none in BLE range — pair via QR tab)" (`MainActivity.kt:235-236`), picker says "No paired friends yet" (`:256-257`) | `PairedFriendsAuditTest.pairingIsLostWhenTheServiceRegistryIsRecreated` (ACTIVE, documents defect) + `pairingSurvivesRegistryRecreation` (RED, `@Ignore`) | **S1** | **Certain** — every restart | no |
| **F-02** | **Scanning your own QR pairs you with yourself** | No code compares the scanned id to `ownUserId`; `importQrUri` calls `pairFriend` unconditionally (`LinkUpBleService.kt:283`) | Open QR tab on one phone → tap "Scan QR with Camera" → point it at your own screen | `PairedFriendsAuditTest.youCanPairWithYourself` (ACTIVE) + `pairingWithOwnUserIdIsRefused` (RED) | S2 | High — this is the first thing a lone tester does | no |
| **F-03** | **First scan after install often shows a dead/black preview** — two `openCamera()` calls race | First run: `onResume` finds CAMERA ungranted and returns (`QrScanActivity.kt:110-113`). The permission dialog pauses the activity, and `onPause` nulls the handler (`:121-125` → `stopBackgroundThread` `:270-274`). `onRequestPermissionsResult` then calls `openCamera()` (`:133-134`) with `bgHandler == null`; `onResume` runs right after and calls `openCamera()` **again** (`:114-115`) because `isAvailable` is now true. Two `ImageReader`s (`:161`), two `openCamera`s on one camera id (`:204`), one of them orphaned | Fresh install → tap "Scan QR with Camera" → tap **Allow** → observe whether preview is live. Resume/retry often works, which reads as "flaky" | **none** — needs a device; the mechanism is a race, a unit test cannot express it | **S1** | High on first use | **yes** |
| **F-04** | **Camera failures are silent** — preview stays black, hint text still says "Point camera at…" | `onConfigureFailed` is `= Unit` (`QrScanActivity.kt:247`); `onError` only closes the camera (`:216-218`); `onDisconnected` same (`:212-214`). Only the synchronous `openCamera` throw has a UI path (`:222-224`) | Force a configure failure (e.g. start a video call / another camera app in split screen, then scan) — no error is shown | none (device) | S2 | Medium | **yes** |
| **F-05** | **QR is clipped and unscannable on low-density screens** | Bitmap is 440 **px** (`MainActivity.kt:286`); `ImageView` is fixed 480×480 **px**, not dp (`:528`); host `LinearLayout` has 20 px side padding (`:419`) inside a `ScrollView` (`:410`). Child is measured at exactly 480 px, so it overflows and is clipped whenever screen width < 520 px — every mdpi (360 px) and hdpi (480 px) device | Run on a 360×640 mdpi phone/emulator: right edge of the QR is cut off, other phone cannot focus it | none (device) | S2 | Medium — budget/festival phones | **yes** |
| **F-06** | **Rotation mid-scan restarts the camera** | `QrScanActivity` has no `android:configChanges` and no orientation lock (`AndroidManifest.xml:49-51`), so rotating destroys and recreates the activity; `scanned` (`QrScanActivity.kt:48-49`) resets and the camera reopens | Start scanning, rotate the phone — preview blinks and re-acquires | none (device) | S3 | Medium | **yes** |
| **F-07** | **Whitespace-only display name: iOS accepts, Android rejects** | Android `name.isBlank()` (`QrPayloadCodec.kt:82`) vs iOS only `!decodedName.isEmpty` (`IdentityCodec.swift:236`) | Paste `linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=%20%20` on both platforms | `QrPairingPayloadAuditTest.whitespaceOnlyNameIsRejectedHereButAcceptedOnIos` (ACTIVE) + `whitespaceOnlyNameVerdictMustMatchIos` (RED); probe row `whitespace-only name %20%20` | S3 | Low — no app path emits it | no |
| **F-08** | **Unencoded astral rune (emoji) is silently corrupted to `??` on Android** | `rfc3986Decode` walks UTF-16 **code units** and encodes each separately — `ch.toString().toByteArray(Charsets.UTF_8)` (`QrPayloadCodec.kt:160-161`) — so a surrogate pair becomes two lone surrogates, each the encoder's replacement byte `0x3F`. iOS walks UTF-8 **bytes** (`IdentityCodec.swift:294-315`) and preserves it. Proven: android `3f 3f` vs ios `f0 9f 9a 80` | Paste `linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=🚀` (or hand-make a QR) → Android pairs a friend literally named `??` | `rawAstralRuneIsSilentlyCorruptedToQuestionMarks` (ACTIVE) + `rawAstralRuneMustNeverSilentlyCorrupt` (RED); probe §4 | S2 (silent data corruption) | Low — both encoders always percent-encode, so only hand-written / third-party payloads hit it | no |
| **F-09** | *Refuted:* "scanner returns a URL with a trailing slash / percent-escapes" | Not reachable: the scanner is our own bundled ZXing and returns the encoded bytes verbatim (`QrScanActivity.kt:188-190`); nothing appends or rewrites. A trailing slash in the host is a clean error, not a crash: `linkup://pair/?…` → `Unknown linkup host: pair/` (`QrPayloadCodec.kt:66`), and iOS gives `unsupportedHost(pair/)` | — | `trailingSlashAfterHostIsACleanError` (ACTIVE); probe row `trailing slash in host` — **both platforms reject identically** | — | — | no |
| **F-10** | Organizer `kid` accepts a sign prefix on Android, rejected on iOS | Android `kidStr.toIntOrNull()` accepts `+5` / `-0` → key_id 5 / 0 (`QrPayloadCodec.kt:96`); iOS requires every byte to be an ASCII digit (`IdentityCodec.swift:246-250`) | Paste `linkup://org?v=1&kid=+5&pk=<64 hex>&l=x` on both | `orgKidAcceptsSignPrefixButIosDoesNot` (ACTIVE) + `orgKidMustRejectSignPrefix` (RED); probe rows `org kid with +` / `-0` | S3 | Very low | no |
| **F-11** | Rejection is displayed in the success colour | `qrStatusView` is created green (`MainActivity.kt:567`, `#22C55E`) and shows both `"Paired …"` and `"Error: …"` (`LinkUpBleService.kt:279,286` → `:290`) | Paste `linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=Alex` → "Error: Unsupported QR version: v=2" in green | none | S3 | Medium (always, but cosmetic) | no |
| **F-12** | QR image never retried after a failed render | `lastQrUriRendered` is assigned **before** the render attempt (`MainActivity.kt:284-286`), so a `runCatching` failure leaves the tab permanently blank until the display name changes | Force an OOM during render; tab stays empty | none | S3 | Low | **yes** |
| **F-13** | *Refuted:* "no Google Play services ⇒ no scanning" | ML Kit is not used at all; `com.google.zxing:core:3.5.3` is packaged in the APK (`build.gradle.kts:44`). **This is a strength, not a defect** — non-GMS devices scan fine | Install on a GMS-free device — should work | — | — | — | (would need a non-GMS device to *confirm*, but the dependency graph settles it) |

### Hypotheses from the brief that did not survive

- **"ML Kit / no GMS device"** — no ML Kit. F-13.
- **"Trailing slash / percent-escape mangling from the scanner library"** — the scanner is
  ZXing over our own bytes; nothing rewrites them. F-09.
- **"A payload emitted by an older app version is unparseable"** — at the audit base
  (`b6531f2`) `v=1` was the only version emitted by either app, and the string `pair?v=2`
  appeared only in rejection tests (`ProtocolEdgeCasesTest.kt:221`,
  `BLEFixturesTests.swift:146`). **As of main `1bcc4bf` this is no longer true:** Android
  emits `v=2` (`QrPayloadCodec.kt:84-87`) and accepts `v=1` for compatibility
  (`:150-152`), so a v=1 payload from an older build is still readable — no
  unparseable-old-payload defect, but the `v=2` field set is a new surface this audit does
  not cover. Both platforms reject an unknown `v` cleanly with a visible message rather
  than crashing.
- **"Two simultaneous scans corrupt the record"** — `PeerSessionRegistry` is `@Synchronized`
  throughout, `pairFriend` is last-writer-wins on a `Map` keyed by `user_id`, and only one
  `QrScanActivity` can be foreground at a time. Cleaning rows for different ids both
  survive. No defect found.
- **"Duplicate adds"** — idempotent by construction; see
  `PairedFriendsAuditTest.duplicatePairingIsIdempotent`.
- **"The other platform cannot parse our payload — top finding"** — **it can.** See §3.

---

## 3. Cross-platform payload cross-check

I ported both codecs line-for-line into `docs/ops/qr-parity-probe.mjs` and diffed them.
**For every payload either app can actually generate, the two platforms agree
byte-for-byte.** The 9-vector canonical set is committed as `fixtures/qr-v1.json`.

Agreement on app-generated payloads, from the probe's matrix (all rows `A->i` and `i->A`
= `ok`, `uri==` = `yes`): `Alex Doe!`, `Ana Ștefan`, `Alex`, `Main Stage`, `O'Brien & Co`,
`a+b`, `100%`, `32×'x'`, `日本語の名前`, `🚀 Rave`, `tab\tname`, `Ünïcødé`.

The only byte differences found are on payloads **no LinkUp app emits**, listed as F-07,
F-08, F-10 above, plus two codec-level ones that are neutralised in the apps:

| Input | Android | iOS | Verdict |
|---|---|---|---|
| `n=🚀Rave` (raw) | `??Rave` → bytes `3f 3f 52 61 76 65` | `🚀Rave` → `f0 9f 9a 80 52 61 76 65` | **real divergence** (F-08) |
| `n=%20%20` | reject `Display name 'n' must not be empty` | accept `"  "` | **real divergence** (F-07) |
| `kid=+5`, `kid=-0` | accept as 5 / 0 | reject `invalidParameter(kid)` | **real divergence** (F-10) |
| `  linkup://pair…` (leading space) | accept (trim in `parse`, `QrPayloadCodec.kt:44`) | reject at codec level, but `AppState.swift:432` trims first → accept | not user-visible |
| `…&n=Alex\r\n` | accept `"Alex"` | accept `"Alex\r\n"` at codec level only; `AppState.swift:432` `trimmingCharacters(in: .whitespacesAndNewlines)` → `"Alex"` | not user-visible |
| `n=` (empty) | encoder refuses; parser rejects | **encoder emits it** and its own parser then rejects | iOS self round-trip hole; iOS lane |

Encoding is identical by construction: both walk UTF-8 bytes and escape everything outside
RFC 3986 unreserved with uppercase `%XX`, space → `%20`, never `+`
(`QrPayloadCodec.kt:125-144` vs `IdentityCodec.swift:277-291`). `isValidUserId` also
matches exactly — 8 bytes, not all `0x00`, not all `0xff`
(`BleSpec.kt:104` vs `IdentityCodec.swift:73-77`).

**One asymmetry the F2-01 cross-OS run will exercise:** Android trims the display name on
encode (`QrPayloadCodec.kt:32`, `displayName.trim()`), iOS does not (`IdentityCodec.swift:185`).
A name of `"  padded  "` therefore yields `n=padded` on Android and
`n=%20%20padded%20%20` on iOS. Both sides parse each other correctly, so it is cosmetic —
but the two phones will display *different* names for the same friend.

---

## 4. Two ZXing hypotheses, settled with `javap` (not Gradle)

Decompiled from the exact jar the app uses
(`~/.gradle/caches/…/com.google.zxing/core/3.5.3/…/core-3.5.3.jar`):

1. **`decodeWithState` + `reset()` dropping the hints** — *refuted for 3.5.3*. `reset()` no
   longer nulls `readers`; it calls `Reader.reset()` on each. So the `POSSIBLE_FORMATS` /
   `CHARACTER_SET` hints set once at `QrScanActivity.kt:51-58` survive every frame.

   ```
   public void reset();
       1: getfield  #4  // Field readers:[Lcom/google/zxing/Reader;
       4: ifnull  40
       ...
      29: invokeinterface #47, 1  // InterfaceMethod com/google/zxing/Reader.reset:()V
   ```

2. **`PlanarYUVLuminanceSource` throwing on the crop rectangle** — *refuted*. The only
   validation is the bounds check; there is no `yuvData.length` check, and the call site
   (`QrScanActivity.kt:170-179`) passes `dataWidth = yPlane.rowStride`, `dataHeight = 480`,
   `left=0, top=0, width=640, height=480`, which satisfies it.

   ```
   26: new  #2  // class java/lang/IllegalArgumentException
   30: ldc  #3  // String Crop rectangle does not fit within image data.
   ```

So the scanner itself is sound; the defects are in lifecycle (F-03/F-04/F-06) and state
(F-01/F-02).

---

## 5. Reproducible commands and real output

```
$ node docs/ops/qr-parity-probe.mjs
```

```
=== 1. SPEC §8.1 / F2-01 golden vectors ===
  spec example parses on Android: {"ok":true,"payload":{"kind":"pair","userId":"a1a1a1a1a1a1a1a1","displayName":"Alex!"}}
  spec example parses on iOS    : {"ok":true,"payload":{"kind":"pair","userId":"a1a1a1a1a1a1a1a1","displayName":"Alex!"}}
  Android encode("Alex Doe!") = linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21
  iOS     encode("Alex Doe!") = linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21
  F2-01 expected              = linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21
  ANDROID MATCHES §8 EXPECTATION: true
  IOS     MATCHES §8 EXPECTATION: true
  Android encode("Ana Ștefan") = linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=Ana%20%C8%98tefan
  iOS     encode("Ana Ștefan") = linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=Ana%20%C8%98tefan
  IDENTICAL: true
```

```
=== 4. Isolated: raw (unencoded) astral rune in n= ===
  uri      linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=🚀
  android  "??"
  ios      "🚀"
  android bytes 3f 3f
  ios     bytes f0 9f 9a 80
  BYTE-IDENTICAL: false

──────────────────────────────────────────────
divergences: 8   failing assertions: 11
──────────────────────────────────────────────
```

The 8 divergences are the F-07 / F-08 / F-10 rows plus the two codec-level-only rows and
the iOS self-round-trip hole — i.e. the probe exits non-zero *because* the divergences are
real, and it is the CI gate for closing them. The `=== 2 ===` matrix rows (all
`ok/ok/ok/ok yes`) are the evidence that app-generated payloads are safe.

```
$ node docs/ops/qr-parity-probe.mjs --check
fixtures/qr-v1.json OK (9 vectors, byte-identical)
```

```
$ python3 fixtures/test_qr_vectors.py
test_astral_rune_is_percent_encoded_not_raw ... ok
test_display_name_is_one_to_thirty_two_utf8_bytes ... ok
test_display_name_round_trips ... ok
test_hex_is_lowercase ... ok
test_platforms_agree ... ok
test_space_is_percent20_never_plus ... ok
test_truncation_boundary ... ok
test_uri_shape ... ok

Ran 8 tests in 0.001s

OK
```

### Why there are new fixture files

`fixtures/` carried `ble-v1.json` and `widget-seed.json` but **no QR payload vectors**, so
§8 was pinned only by two hand-written unit tests (one Kotlin, one Swift) that could drift
apart silently — which is exactly the class of bug F-07/F-08/F-10 are. `fixtures/qr-v1.json`
closes that, generated by `--emit-fixtures` (which refuses to emit a vector the two
platforms disagree on) and gated by `--check`, matching the `fixtures/generate.py --check`
convention in `fixtures/FORMAT.md`.

---

## 6. What I could not test, and why

- **Anything needing a camera or a phone.** F-03, F-04, F-05, F-06, F-12 are marked
  "Device: yes". In particular the F-03 double-`openCamera` race is a lifecycle race; a JVM
  unit test cannot express it and Robolectric would not reproduce real
  `CameraDevice.StateCallback` timing.
- **Anything needing two phones.** The mutual-scan happy path, and the F2-01 / F2-06
  cross-OS rows of `docs/TEST_MATRIX.md`, remain **Pending** there.
- **The proposed Kotlin tests were not compiled.** The Gradle/Java lane is held by another
  agent per the task brief, so I did not run `./gradlew :app:testDebugUnitTest` and cannot
  claim these two files compile or pass. They are written against the current public API
  (`QrPayloadCodec`, `QrParseResult`, `PeerSessionRegistry`, `PeerIdentity`) and the two
  `@Ignore`d RED tests are disabled precisely so a syntax-level problem cannot break that
  agent's build. The RED tests that WILL fail once enabled are:
  `QrPairingPayloadAuditTest.rawAstralRuneMustNeverSilentlyCorrupt`,
  `…whitespaceOnlyNameVerdictMustMatchIos`, `…orgKidMustRejectSignPrefix`,
  `PairedFriendsAuditTest.pairingSurvivesRegistryRecreation`,
  `…pairingWithOwnUserIdIsRefused`.
- **iOS behaviour is inferred from source, not executed.** No Xcode/macOS here, so the Swift
  side of the parity argument rests on my (line-by-line) port in the probe, not on
  `swift test`.
- **`LinkUpBleService.importQrUri` itself is not unit-testable as written** — it needs a
  `Context` and its methods are not pure. F-01/F-02 tests therefore target
  `PeerSessionRegistry`, and poking a real self-pair through the UI is a device step.

---

## 7. Suggested reading order for the fix

Ranked by likelihood of being the thing the user actually hit:

1. **F-01** — pairing works, then vanishes. Certain on every restart, matches "doesn't work
   well" exactly, and is an Android/iOS asymmetry the demo will expose.
2. **F-03** — first-run dead preview, fixed by retrying. Reads as flakiness.
3. **F-02** — self-pair, the first thing a single-tester tries.
4. **F-05** — clipped QR on low-density hardware.
5. **F-04 / F-06 / F-12** — silent failures that turn the above into "nothing happens".
6. **F-07 / F-08 / F-10 / F-11** — correctness and polish.

F-01 and F-02 are pure Kotlin and testable on the JVM the moment the Gradle lane frees up;
F-03/F-04/F-05/F-06 need a device pass.
