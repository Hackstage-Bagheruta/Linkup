# ANNOUNCE-PEER-RELAY — one announcement, two arrival paths, one verdict

**Task:** an organizer announcement relayed **phone to phone** must validate exactly like one fetched from the
web. **Branch:** `feat/announce-peer-relay` (off `origin/main` @ `92cc42a`).

**Status of this document:** the core half is implemented and proven by a runnable suite
(`node --test core/announce/ingest.test.mjs`). The iOS half is implemented and has an XCTest suite, but **has not
been compiled on this host** (Fedora, no `swiftc`, no Xcode): see §6.

---

## 1. What an announcement actually is

One object, everywhere: a **signed BCAST frame** — type `0x03`, `dst_id = ff..ff`,
`payload = key_id (1 byte) || kind (1 byte) || body (UTF-8)`, `kind 0x01 = ALERT`, `kind 0x02 = STAGE_UPDATE`
(`docs/SPEC.md` §5.1/§5.3/§7.1). The signature is Ed25519 over `signedBytes` = the 38-byte header **with
`hop_count` forced to 0**, then the payload. Hop count and hop trace are therefore *outside* the signature, which
is what lets a stranger relay a frame it cannot re-sign (`core/reports/report.mjs:189`).

Because the frame is self-authenticating, the transport is bookkeeping. The two transports:

| | HTTP (desk → phone) | BLE (peer → phone) |
|---|---|---|
| bytes | `frame_hex` from `GET /device/v1/announcements` | the reassembled frame the radio hands over |
| hops spent | none (desk rows are hop 0) | 1 per phone that forwarded it, `max_hops ≤ 2` |
| who vouches | nobody — the desk is just another courier of its own signature | nobody — the forwarding peer is just a courier |

## 2. The trace — where each path's bytes are judged

### 2.1 HTTP path

| step | core (reference) | iOS | Android |
|---|---|---|---|
| fetch | — | `AnnouncementsSyncClient.fetchAnnouncements` (`ios/LinkUp/Services/AnnouncementsSyncClient.swift:59`) | `DeviceApiClient.fetchAnnouncementsDetailed` (`android/.../deviceapi/DeviceApiClient.kt:190`) |
| parse row | — | `AnnouncementsResponse.parse` (`Models/AnnouncementsSync.swift`) | `DeviceApiJson.readAnnouncements` (`deviceapi/DeviceApiDto.kt:294`) |
| per-row gate | `AnnouncementIngest.ingest(..., {path:'http', row})` (`core/announce/ingest.mjs:152`) | `AnnouncementDTO.announcementGate` (`Models/AnnouncementsSync.swift:198`) | `ReportSyncCoordinator.pullAnnouncementFrames` (`deviceapi/ReportSyncCoordinator.kt:134`) → `handleIncomingFrame` |
| enters the ONE receive path | `#pipeline` (`ingest.mjs:290`) | `applyAnnouncementRows` → `handleIncomingRawFrame` (`AppState.swift:2569` → `:2133`) | `LinkUpBleService` sync tick → `handleIncomingFrame(HTTP_ANNOUNCEMENT_SOURCE, …)` (`ble/LinkUpBleService.kt:613` → `:2840`) |

**Note the shape:** on both phones the fetched frame is *handed back to the radio receive path*. There is no
"web announcement" code path downstream of the row — the row is only a carrier of `frame_hex`.

### 2.2 BLE path

| step | core | iOS | Android |
|---|---|---|---|
| frame in | `AnnouncementIngest.ingest(raw, {path:'ble', peerId})` | `handleIncomingRawFrame(_:fromPeerId:now:)` (`AppState.swift:2133`) | `handleIncomingFrame(fromAddress, frameBytes)` (`LinkUpBleService.kt:2840`) |
| §6.1 step 3 dedup (no insert) | `#pipeline` seen check | `RelayEngine.receive` step 3 (`Protocol/RelayEngine.swift:377`) | `RelayEngine.onReceiveRaw` step 3 (`protocol/RelayEngine.kt:404`) |
| §6.1 step 4 BCAST verify | `decodeFrame` (`core/reports/report.mjs:260`) | `keyStore.verify(frame:)` (`Protocol/OrganizerKeyStore.swift:171`, called at `RelayEngine.swift:426`) | `orgKeyStore.verifyBroadcast(frame)` (`protocol/OrgKeyStore.kt:110`, called at `RelayEngine.kt:432`) |
| §6.1 step 5 dedup insert | `#insertSeen` (`ingest.mjs:379`) | `RelayEngine.swift:457` | `RelayEngine.kt:445` |
| §6.1 step 6 deliver / step 7 relay | `announcements()`, `relayCopy` (`ingest.mjs:119`) | `RelayEngine.swift:472`, `:504` | `RelayEngine.kt:515`, `:524` |

### 2.3 What is NOT an input to verification

* `peerId` / `fromAddress` — used for logs and the DEBUG demo obstacle only. In `ingest.mjs` it reaches exactly one
  place, the `peerId` field of the delivered announcement (diagnostics). There is no map from peer → key.
* The desk's row (`title`, `body`, `priority`, `expires_ts`, `frame_hex`) — only `frame_hex` carries signed
  content. A row field that disagrees with its own frame is treated as tampering (§4.6).
* Hop count / hop trace — a relay may rewrite them, so they are never trusted for anything except the hop budget.

## 3. Delivery realities (requirement 2)

| reality | rule | where |
|---|---|---|
| **dedupe across both paths** | one `msg_id` set in the one receive path; the second copy on *either* path is `duplicate` and changes nothing (either order) | `ingest.mjs#pipeline`; `RelayEngine.swift:377`; `RelayEngine.kt:404` |
| **hop_count / TTL preserved** | a relay appends itself to the trace and increments `hop_count`; `created_at`, `ttl_sec`, payload and signature are byte-identical, so the frame still verifies downstream and no relay can extend or shorten its life | `relayCopy` (`ingest.mjs:119`), §7.1 signed bytes |
| **an HTTP fetch is not a hop** | a fetched frame keeps the desk's `hop_count` (0) and spends no budget — the internet path adds no radio hop | `ingest.mjs#pipeline` (`path === 'http'`), Android `locallyFetched` (`RelayEngine.kt:524`) |
| **expired dropped** | `now > created_at + ttl_sec` → `expired`, on both paths, and re-checked when a held frame is re-verified | `ingest.mjs`, `RelayEngine.swift:364`, `RelayEngine.kt:376` |
| **arrives before the keys** | held (`pending` / `.awaitingKey`), **never displayed**, re-verified through the same decoder the moment `key_id` appears; if it was badly signed it is then **refused** | `AnnouncementIngest.addOrgKey` (`ingest.mjs`), `OrganizerFrameKeyWaitlist` + `announcementGate` (iOS) |

Before this branch, "arrives before the keys" was a silent loss on both phones: `RelayEngine` returned a final
`.drop(.unknownKey)` and the iOS announcement row returned `nil` before it ever reached the receive path. Nothing
was displayed (correct) but nothing was recoverable either (the gap).

## 4. Refusal matrix (requirement 3)

Every row below is a test in `core/announce/ingest.test.mjs`; the iOS XCTest covers the same cases at the iOS
seams.

| # | case | verdict | where it is decided |
|---|---|---|---|
| 4.1 | bad Ed25519 signature | `signature` | `decodeFrame` / `keyStore.verify` |
| 4.2 | `key_id` 0 (self-signed slot) or `> 8` | `key_id` | §7.1 key table range |
| 4.3 | `key_id` valid but absent from the phone's table | `pending` (held) — never displayed | `unknown_key` handling |
| 4.4 | `src_id ≠ SHA-256(pk)[0..8]` (a peer signing with its own key while claiming the desk's `key_id`) | `src_id` | §7.1 binding |
| 4.5 | `dst_id ≠ BROADCAST_ID` | `dst_id` — refused **by name**, not left to the signature to notice | header rule §5.1 |
| 4.6 | HTTP row's own copy disagrees with its `frame_hex` (`msg_id`, `created_at`, `ttl_sec`, `key_id`, `kind`) | `row_mismatch` | `rowMismatch` (`ingest.mjs:414`), `announcementGate` (iOS) |
| 4.7 | replay of a seen `msg_id` | `duplicate` | dedup set (shared by both paths) |
| 4.8 | expired / future-dated beyond ±300 s | `expired` / `clock_skew` | §6.1 step 2 |
| 4.9 | `hop_count > max_hops` (or `max_hops > 2`) | `max_hops` | §5.2 budget — `hop_count` is unsigned, so this must be explicit |
| 4.10 | a kind that is not ALERT/STAGE_UPDATE | `unknown_kind` | `decodeFrame` |

## 5. The one codec rule (requirement 4)

* **No new opcode, no wire change.** `payload[0]=key_id`, `payload[1]=kind`, body at `payload[2..]` is the
  shipped §5.3 layout.
* **No second codec.** The ALERT/STAGE_UPDATE decode was added *inside* `core/reports/report.mjs#decodeFrame`
  (`report.mjs:260`), next to the LOW-6 kinds, so header rules (length, `dst_id`, reserved `src_id`) and the §7.1
  order (`key_id` → `src_id` → Ed25519) exist once. `core/announce/ingest.mjs` adds only pipeline concerns
  (expiry, dedupe, hop budget, pending keys) — it never parses a frame.
* The announcement wire numbers live in `ANNOUNCE_CONSTANTS` (`report.mjs:28`), **not** inside
  `REPORT_CONSTANTS`: that object is serialised verbatim into `core/reports/traces/report_vectors.json`, and the
  announcement path has no business moving the LOW-6 vectors file.
* The desk's own verifier (`server/org/announce.mjs#verifyAnnouncementFrame`) is treated as an independent second
  opinion: one test drives both implementations over the same bytes and requires the same verdict for every case,
  which is what catches drift in either direction.

**Known duplication left in place (reported, not “fixed” in this branch):** `server/org/announce.mjs` still has
its own ALERT/STAGE_UPDATE decoder for the desk side, as does each phone port (`OrganizerKeyStore.verifyBroadcast`,
`OrganizerKeyStore.verify`). Folding the desk's copy into `core/reports/report.mjs` is a `server/` refactor with its
own conformance surface (`server/org/conformance.test.mjs`, 62 tests) and is not part of this bug.

## 6. What remains Mac/device-only

Nothing below has been run on this host. This branch was built and verified on Fedora; **no Swift was compiled**.

1. `xcodegen generate` then
   `xcodebuild -project ios/LinkUp.xcodeproj -scheme LinkUp -destination 'platform=iOS Simulator,name=<iPhone>'
   CODE_SIGNING_ALLOWED=NO test` — this is the first time `AnnouncementPeerRelayTests.swift`,
   `OrganizerFrameKeyWaitlist.swift` and the `AppState`/`AnnouncementsSync` edits are type-checked. Expect possible
   compile fixes; the logic is covered by the core suite either way.
2. Android side is **unchanged** by this branch: `RelayEngine.onReceiveRaw` already routes HTTP frames through the
   verified path (`LinkUpBleService.kt:613`). Porting the *pending-keys* rule to Kotlin (`OrgKeyStore` +
   `RelayEngine`) is the follow-up; the core module is the reference to port against.
3. A real 3-phone Airplane-Mode run (desk key fetched → announce → relay A→B→C) stays on the field checklist;
   `docs/TEST_MATRIX.md` Gate 2 still needs a physical pass.
4. Nothing was deployed, no key was added to a trust store, and no live desk (CT118/CT120) was written to. This
   branch changes no trust anchor: both `org_keys.json` files stay empty, so a release build still trusts nothing
   until the human lead's web key fetch lands.
