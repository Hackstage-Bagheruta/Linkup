# Transport efficiency: relay selection, phone radios and extra hardware

**Scope:** research and proposal only. No app code, protocol or manifest changes are made here.
**Baseline audited:** `origin/main @ bd687c2` (BLE-SPEC v1.3). All `file:line` references are **frozen at bd687c2**: later commits may shift them. The `RelayEngine.swift/.kt` references were re-checked against a later `main` for TE-0 (`core/relay/engine.mjs` header lists the current lines).
**Checked:** 2026-12-12. Platform support changes often. Every claim marked *uncertain* needs a check on real devices before anyone builds on it.
**Evidence tags:** **[code]** read in this repo · **[doc]** official platform, standard or regulator source · **[forum]** developer reports (anecdotal) · **[calc]** arithmetic in this document, not a measurement · **[opinion]** engineering judgement.

---

## 1. Executive summary

1. **LinkUp has no relay selection today. Every phone relays everything it is allowed to.** Every LinkUp phone that receives a `MSG`, `RECEIPT` or `BCAST` not addressed to it re-queues the frame if `hop_count < max_hops`. It then pushes the frame to every peer it later connects to, until the frame expires (1 h for `MSG`) or a `RECEIPT` removes it. Peers to connect to are picked in scan-callback order or map-insertion order. RSSI, density and battery play no part. This is 2-hop epidemic flooding. It works for a demo with 3–10 phones. In a dense crowd it spends most of the radio budget on redundant GATT connections. **[code]**
2. **The bottleneck is connections, not bytes.** Each delivery is a full GATT connection: connect, discover services, read `IDENTITY` (for unknown peers), negotiate MTU, write chunks with response, disconnect. Each phone has at most 4 outbound slots. Phones also connect to every *unknown* LinkUp peripheral just to learn its `user_id`. Android address rotation repeats this roughly every 15 min. With n LinkUp phones in range, identity reads alone cost on the order of n connections per phone, and about n² across the neighbourhood. **[code] [calc]**
3. **The biggest real-world loss is iOS in the background, not packet loss on the air** **[opinion]**. A backgrounded iPhone moves its service UUID to Apple's "overflow area", which Android scanners cannot match by UUID. The protocol is push-only (the sender is always the central), so a pocketed iPhone can still *send* but is hard to *reach*. **[doc] [code]**
4. **Quick wins that keep the wire format (§4):** local relay policy only. Count duplicates and stop pushing once neighbours already have the frame. Give each relay a copy budget (spray-and-wait style) that shrinks as the HLL crowd estimate grows. Rank connection targets: destination first, then RSSI. Give own messages separate queue room from relayed ones. Purge stage updates that a newer one has replaced. Rate-limit identity-read connections when density is high. These need a short SPEC note (§6.2 currently says to write *every* eligible frame), but no byte on the air changes.
5. **Protocol changes worth making (§5), in order:** (a) a short rotating token in the advertisement or scan response, so phones stop connecting just to read `IDENTITY`; (b) a **bidirectional session**: a new `SUMMARY` characteristic (Bloom/GCS filter of held `msg_id`s) and an `OUTBOX` notify path. One connection then exchanges what each side lacks, in both directions. This also lets a backgrounded iPhone *pull* its messages when it connects out. (c) For `MSG`/`RECEIPT` only, a copy-count field in the currently reserved header byte. All three can be additive and backward-compatible.
6. **Other phone radios: none is a cross-platform win today.** Wi-Fi Aware arrived in iOS 26, but it needs system pairing first. Developers report that the iPhone↔Android data path is not reliably working. **[doc] [forum]** Multipeer Connectivity is Apple-only and stops in the background. UWB has no app data channel. iOS NFC cannot do peer-to-peer outside an EEA entitlement. Audio modems manage about 8–16 B/s in a loud field *(uncertain: a single source, not measured here)*. Coded PHY (long range) is not available to iOS apps. **BLE stays the only universal transport.** Wi-Fi Aware is worth a time-boxed interop spike, Android↔Android first.
7. **Best option besides Bluetooth: organizer-placed fixed relay posts.** These are mains- or battery-powered boxes at stages, towers and bars. Each has a BLE front end that speaks the *existing* LinkUp GATT protocol to phones, plus a backhaul between posts: the organizer's wired or Wi-Fi production network where it exists, LoRa at 869.4–869.65 MHz (500 mW e.r.p., ≤10 % duty cycle, license-exempt in the EU) where it does not. Phone → post A → post B → phone uses exactly the 2 relays v1 allows, so phones need **no wire change**. LoRa capacity is small (§6.3), so LoRa should carry organizer broadcasts and rate-limited long-distance friend traffic only.

---

## 2. How it works today

### 2.1 Air interface and roles

| Aspect | Current behaviour | Ref |
|---|---|---|
| Roles | Every phone is a GATT peripheral (advertises, hosts `INBOX`) and a central (scans, connects, writes). **The sender is always the central.** There is no notify/pull path. | `docs/SPEC.md:37-47` |
| Advertisement | Flags + 128-bit `LINKUP` UUID only (21 of 31 bytes). Nothing may depend on advert payload, because iOS cannot add service/manufacturer data. | `docs/SPEC.md:49-60`; iOS `ios/LinkUp/BLE/LinkUpBLEManager.swift:367-373`; Android `android/app/src/main/java/org/linkup/app/ble/LinkUpGattServer.kt:178-190` (`ADVERTISE_MODE_LOW_LATENCY`, `TX_POWER_HIGH`) |
| Scanning | iOS: `withServices: nil` + allow-duplicates in foreground (for the HLL crowd count), UUID filter in background. Android: `SCAN_MODE_LOW_LATENCY` with a `LINKUP` filter, plus a second unfiltered `LOW_POWER` scan for HLL. | `LinkUpBLEManager.swift:478-490`; `LinkUpGattClient.kt:144-166` |
| Identity | A central reads `IDENTITY` (`user_id` + name) over GATT once per *new peripheral handle*. Android rotates its address about every 15 min, which forces a re-read. | `docs/SPEC.md:62-75` |
| MTU / chunking | MTU 185 requested, `W = min(mtu−3, 512)`. Frames ≤ 512 B are split into chunks with a 4-byte header. Writes are with response and strictly sequential. An incomplete reassembly is dropped after 10 s or on disconnect. | `docs/SPEC.md:77-109` |
| Connection limits | ≤ 4 simultaneous outbound connections. Disconnect when nothing is eligible. 10 s per-peer cooldown unless a new frame becomes eligible. iOS connect watchdog 10 s. Android session timeout 15 s. Android failure backoff 3/6/12 s. | `docs/SPEC.md:88-90`; `BLEConstants.swift:66-67`; `LinkUpBLEManager.swift:56-60`; `LinkUpGattClient.kt:452`; `OutboundRetryPolicy.kt:147` |
| Background | iOS declares `bluetooth-central` / `bluetooth-peripheral` with state restoration (LOW-9). Android runs a `connectedDevice` foreground service. The SPEC still calls v1 discovery "foreground-only" because Android cannot match a backgrounded iPhone's overflow-area UUID. | `ios/project.yml:36-38`; `LinkUpBLEManager.swift:209-224`; `AndroidManifest.xml:58`; `docs/SPEC.md:55-58`; `docs/research/ios-ble-background-restoration.md` |

### 2.2 Network layer: how "relays" are chosen

There is **no explicit relay or emitter election**. The behaviour comes from four rules:

1. **Relay admission: every eligible receiver becomes a relay.** On receive, after validation, expiry, dedup and signature checks, a frame is relayed if its type is `MSG`/`RECEIPT`/`BCAST`, it is not addressed to us, `hop_count < max_hops` (`max_hops` is 2 by default and at most 2), and our id is not in `src_id` or the Hop Trace. The relay appends its `user_id` to the trace and enqueues the copy. There is no probability, counter, RSSI or density check.
   - iOS: `ios/LinkUp/Protocol/RelayEngine.swift:320-333`
   - Android: `android/app/src/main/java/org/linkup/app/protocol/RelayEngine.kt:277-287`
   - Spec: `docs/SPEC.md:259-263`, `:561` ("`max_hops = 2` for every type").
2. **Per-peer eligibility: push to anyone who has not had it.** A queued frame is eligible for peer P if P is not in `sent_to`, P ≠ `src_id`, P is not in the Hop Trace, and (once `hop_count == max_hops`, except `BCAST`) P == `dst_id`. Ordering is "`dst_id == P` first", then insertion order. Only when the last chunk is acked is P added to `sent_to`. The sender cannot know whether P already has the `msg_id`. P will simply drop it as a duplicate.
   - iOS `RelayEngine.swift:396-431`, `:434-440`; Android `RelayEngine.kt:300-311`, `:348-357`; Spec `docs/SPEC.md:265-275`.
3. **Connection target selection: whoever shows up.**
   - iOS: every scan callback for a known peer with eligible frames triggers `tryConnectKnownPeerIfNeeded`. Unknown peripherals trigger `tryConnectUnknownPeripheral` (an identity read with a 5 s retry backoff) whenever a slot is free. `LinkUpBLEManager.swift:563-571`, `:826-847`, `:849-904`.
   - Android: `handleScanResult` connects to any unknown address (identity read), or to a known peer with work if cooldown allows. `attemptDrainKnownPeers` walks `peerRegistry.snapshots()` in `LinkedHashMap` insertion order. `LinkUpGattClient.kt:216-240`, `:259-292`; `OutboundRetryPolicy.kt:83-105`; `PeerSessionRegistry.kt:59`, `:145-151`.
   - Neither platform ranks by RSSI, by "is this the destination", by how many copies already exist, or by battery.
4. **Store-and-forward and cleanup.** The queue holds frames until expiry: cap 256, and when full it evicts the frame expiring soonest, *regardless of whether it is ours or relayed*. A valid `RECEIPT` seen by any node on its path removes the acknowledged `MSG` from that node's queue. In effect, the RECEIPT acts as a DTN "anti-packet". The dedup set is capped at 4096 and persisted. Superseded `BCAST` stage updates are only replaced *for display*. Older copies stay queued and keep being pushed.
   - iOS `RelayEngine.swift:285-288`, `:484-501`; Android `RelayEngine.kt:234`, `:265-267`, `:380-391`.

**ACK / retry today.** End-to-end delivery is the `RECEIPT` frame, which is relayed like a `MSG`. The link layer relies on ATT write-with-response. There is no hop-by-hop "I already have it" signal and no retry to the *same* peer, because `sent_to` blocks it. **[code]**

### 2.3 What this costs at festival scale **[calc]**

These are simple worst-case counts, not measurements.

- **Transfers per 1:1 message.** The origin has k LinkUp neighbours. It pushes to all k of them, each at hop 1. Each of those may push to all *its* neighbours (hop 2, held for `dst` only), so the total is up to **k + k²** frame transfers, each a GATT connection unless batched with other frames to the same peer. For k = 30 that is up to about 930 transfers for one 280-byte chat message. In practice contact time and the 4-slot limit cap this, which means *useful* frames wait behind redundant ones.
- **Identity reads.** n LinkUp peripherals in range each need about 1 identity connection per phone per address rotation (about 15 min for Android). For n = 100 that is about 100 connections per phone per 15 min before any message moves.
- **Queue pressure.** With `BCAST` (TTL 1800 s by default on Android, `BleSpec.kt` `DEFAULT_BCAST_TTL_SEC`) plus relayed `MSG`/`RECEIPT` (3600 s) from many sources, a 256-slot queue can fill in a dense area. Eviction by "soonest expiry" can then drop the user's *own* fresh message before a stale relayed one.
- **Background iPhones.** The crowd-calibration report estimates 25–40 % iOS share at the festival (`docs/research/crowd-calibration.md` §3). Pocketed iPhones become mostly unreachable from Android under the push-only model.

The 2.4 GHz medium is also contended. Many BLE advertisers on 3 channels behave like ALOHA. Studies of dense advertising report collisions rising with node count, and partial recovery through the capture effect [B1–B3]. LinkUp's advertising is a small part of the airtime in a crowd full of earbuds and watches. Its *connections* are the part LinkUp controls.

---

## 3. Ranked recommendations

Impact and effort are relative **[opinion]**. "Wire change" means bytes on the air or GATT layout change.

| # | Recommendation | Impact | Effort | Platforms | Wire change? | Main risks |
|---|---|---|---|---|---|---|
| 0 | **Measure first:** add per-frame counters (transfers, duplicate receptions, time-to-RECEIPT, connection outcomes) to `LOG-v1`. Build a small discrete-event simulator in `core/relay/` (JS, like `core/signal`) that replays policies on synthetic crowd traces. | Enables everything below | S–M | both + core | No | None. Without it, parameter choices are guesses. |
| 1 | **Local relay policy:** duplicate-counter suppression, a per-relay copy budget shrinking with HLL density, purge of superseded stage updates, separate queue quotas (own > dst-direct > relayed, per-source fairness) | High: cuts redundant transfers by an order of magnitude **[calc]** | S–M | both | **No** (SPEC note on §6.2 "write every eligible frame") | Too aggressive suppression lowers delivery. Tune in the simulator. |
| 2 | **Connection economics:** rank targets (dst first, then RSSI above a floor, then fewest copies given). Rate-limit identity-read connects at high density. Batch all eligible frames per connection. | High | S | both | **No** | An RSSI floor can starve weak but unique links. Keep a small exploration share. |
| 3 | **Advertised short token + "has work" flag** (Android: 128-bit service data in scan response; iOS foreground: local name) so phones skip identity connections | High in dense crowds | M | both (iOS foreground only) | **Yes, additive** (advert content; frames unchanged) | iOS local-name length and scan-response behaviour need device checks *(uncertain)*. Privacy of a rotating token. |
| 4 | **Bidirectional session + anti-entropy:** a `SUMMARY` (read) characteristic with a Bloom/GCS filter of held `msg_id`s, and an `OUTBOX` (notify) path so the peripheral returns frames for the central | High: removes duplicate pushes, halves connections, lets backgrounded iPhones pull | M–L | both | **Yes, additive GATT** (old peers lack the chars → fall back) | More state machine. iOS notify throughput limits. Filter false positives (about 1 % at about 10 bits per element). |
| 5 | **Organizer relay posts** (BLE front end + LAN/LoRa backhaul) | High where deployed; independent of phone OS limits | M–L (hardware + ops) | infra | **No** for phones; optional SPEC note | Cost, power, theft. Posts can read unencrypted `MSG` (v1 scope cut). LoRa capacity is small. |
| 6 | **Copy-count field for `MSG`/`RECEIPT`** in header byte 5 (binary spray-and-wait), and optional density-adaptive `max_hops` 1–3 | Medium | M | both | **Yes** (byte 5 semantics; `max_hops` cap) | Byte 5 is covered by the `BCAST` signature (`SPEC.md` §7.1), so it can't be mutable for `BCAST`. `max_hops 3` breaks the v1 "no mesh" cut and old receivers drop it (`max_hops > 2`). |
| 7 | **Wi-Fi Aware spike** (Android↔Android, then iOS 26↔Android) for friend-to-friend bulk or a future media feature | Low now, potentially high later | M | Android 8+ hardware-dependent; iOS 26+ | New transport | iPhone↔Android interop reported broken. Pairing UI is unacceptable for anonymous relaying. |
| 8 | **BLE 5 extended advertising for connectionless `BCAST`** from Android phones and organizer beacons | Medium for broadcasts | M | Android ext-adv capable devices; iOS scanning only, inconsistent | **Yes** (new advert format) | iOS cannot *send* extended adverts. iOS reception of extended adverts reported inconsistent *(uncertain)*. |
| 9 | L2CAP CoC for bulk transfer | Low for 280-byte chat | M | iOS 11+, Android 10+ (API 29) | Yes (new channel) | Secure iOS↔Android channels reported failing. Insecure channels worked in one report [P6]. |
| — | FEC / network coding | **Not recommended now** | — | — | — | Losses come from missed contacts and disconnects, not bit errors. ATT write-with-response already retransmits. Frames are ≤ 3 chunks at MTU 185. |

**`LOG-v1` counters (rec. 0) and compatibility.** The counters are additive. Records keep `"v": 1`, new fields go into `detail` as new keys, and new events get new `ev` names. Gate 2 consumers keep working: `tools/gate2_check.py` rejects only `v != 1` and ignores unknown `ev` values and extra `detail` keys. No existing event, field or meaning changes. The exact counter set is in `docs/spec/LOG-v1-relay-counters.md` (TE-0).

---

## 4. Quick wins without a wire-format change

All of these are local policy in `RelayEngine` (both platforms) and the connection schedulers. Phones running old and new versions interoperate unchanged. The SPEC needs a short note, because §6.2 literally says "write the eligible frames" on every connection. Changing that to "MAY limit relayed (non-`dst`) frames per local policy" changes no byte.

### 4.1 Counter-based suppression **[doc: Ni et al. 1999; Trickle RFC 6206]**
Today a duplicate is dropped silently (`RelayEngine.swift:254-259`, `RelayEngine.kt:205-208`). Instead:
- On a duplicate `msg_id` that we hold in our outbound queue as a relay copy, increment `dupCount` on that entry.
- If `dupCount ≥ C` (start with C = 2–3, tune in the simulator), stop offering the copy to non-`dst` peers. Keep it for `dst` only, so store-carry-forward still works.
- This is the classic broadcast-storm counter scheme [R1] and the same idea as Trickle's suppression, where a node stays quiet once it hears k consistent transmissions [R2]. Meshtastic's managed flooding cancels a rebroadcast when it hears a neighbour rebroadcast [R5]. Bitchat cancels a scheduled relay when a neighbour relays first on nodes with 3+ peers [R6].

### 4.2 Copy budget per relay (local spray-and-wait) **[doc: Spyropoulos et al. 2005]**
- Origin: offer a new `MSG` to all peers as today. Origin copies are the most valuable and the user is waiting.
- Relay (hop 1): offer the copy to at most **L** non-`dst` peers, where L shrinks with density. For example L = 4 when the HLL "nearby" estimate is low and L = 1–2 at high density. HLL estimates are already computed on both platforms (`core/signal/windowed_hll.mjs`, Android `WindowedHll`).
- Hop-2 holders already send only to `dst` (`RelayEngine.swift:419`), which is the "wait" phase.
- Effect **[calc]**: worst case falls from k + k² to roughly k + k·L. For k = 30 and L = 2 that is about 90 instead of about 930.
- Spray-and-wait shows that a few well-spread copies give delivery close to epidemic routing with far fewer transmissions [R3]. Bitchat uses a copy budget for its courier messages [R6].

### 4.3 Density-adaptive fanout for `BCAST`
`BCAST` must reach everyone, so suppression should be gentler. Use counter suppression with a higher C, plus a deterministic subset. Bitchat sends broadcasts to about log₂(degree) links chosen by a hash of the message ID [R6]. Stage updates also need:
- **Supersession purge:** when a newer stage update for the same `stage` arrives, remove older queued copies. Display already keeps only the newest (`RelayEngine.kt:265-267`), but the queue does not. No wire change.

### 4.4 Queue quotas and eviction
Replace "evict soonest-expiring" (`RelayEngine.swift:492-498`, `RelayEngine.kt:382-387`) with:
- reserved slots for **own originated** frames (never evicted by relayed traffic);
- then `dst`-direct relayed frames (hop 2, waiting for their destination);
- then other relayed frames, with a per-`src_id` cap so one chatty or malicious source cannot fill the queue.
- Raise the dedup cap. 4096 × about 16 B is tiny. Losing seen-IDs under load lets old frames be re-accepted. Interop is unaffected because the cap is local.

### 4.5 Connection target ranking
On each scheduling pass (iOS `tryConnectKnownPeerIfNeeded`, Android `selectNudgeCandidates`), sort candidates:
1. peers that are the `dst_id` of a queued frame;
2. peers with the most eligible frames that are *not* suppressed;
3. higher filtered RSSI (the Kalman-filtered value is already in `PeerSnapshot.filteredRssiDbm`), above a floor such as −85…−90 dBm *(placeholder; calibrate with `docs/CALIBRATION_PLAN.md`)*. Weak links fail mid-transfer, and a partial frame is discarded on disconnect (`SPEC.md:107-108`).
4. Keep about 1 of 4 slots for exploration (random eligible peer), so unique weak links are not starved.

Meshtastic does the opposite for *broadcast range*: weaker-SNR receivers rebroadcast first to push the message further [R5]. That suits a single shared LoRa channel. LinkUp pays per connection, and a failed connection costs a 3–12 s backoff, so reliability should come first. The simulator should check both. **[opinion]**

### 4.6 Identity-read throttling
- At high density, cap unknown-peripheral connects to a budget per minute (for example 1 identity read per 2–3 s) and prefer the strongest RSSI unknowns.
- Rely on cached `user_id` plus RSSI and timing continuity to re-bind a rotated Android address where possible.
- This trades slower discovery of strangers for capacity. Friends and `dst` peers matter most. Recommendation 3 removes the problem properly.

### 4.7 Batch and keep-alive
Already partly done: both platforms drain all eligible frames per connection. Two more steps:
- Before disconnecting, re-check for frames that became eligible *during* the session.
- At high density, prefer a short linger (1–2 s) over disconnect-then-reconnect. A reconnect costs a full connect plus discovery. The 10 s cooldown rule stays.

### 4.8 Battery-aware relaying
If battery is below a threshold (for example 20 %) or the OS is in low-power mode, set relay budget L = 0 except for `dst`-direct and `BCAST`. The node still delivers to and receives for itself. This needs no wire change. Users at the festival care more about their phone lasting the night than about relaying for strangers. **[opinion]**

---

## 5. Changes that need a protocol change

All are designed to be **additive**: old peers ignore them and fall back to v1.3 behaviour.

### 5.1 Short token in the advertisement / scan response (rec. 3)
- **Android:** put 128-bit-UUID service data (AD type 0x21) for `LINKUP` in the **scan response**: 18 bytes of overhead + up to 13 bytes of data. Example data: 6-byte rotating token, 1-byte flags (`has_relay_work`, `wants_pull`, `is_post`), 2-byte summary digest.
- **iOS (foreground only):** iOS apps can advertise only the local name and service UUIDs [P1]. Encode the token in `CBAdvertisementDataLocalNameKey` (base-32/64 text). *Uncertain:* how many name bytes fit and whether Android receives the name via scan response in all scan modes. Check on devices.
- Token = first 6 bytes of `HMAC(user_id_key, epoch_15min)` or simply `SHA-256(user_id || epoch)`. `IDENTITY` is already readable by anyone over GATT, so this does not make privacy worse. A central that knows the token→`user_id` mapping (friends, or anyone it has read before in the same epoch) skips the identity connection.
- `has_relay_work = 0` lets neighbours skip connecting to a peer that has nothing to give.
- SPEC §3.1 says "no field may depend on advertisement payload". Keep that: the token is a *hint*, and GATT `IDENTITY` stays authoritative.

### 5.2 Bidirectional session with anti-entropy (rec. 4)
New characteristics in the `LINKUP` service. Absent on old peers → v1.3 behaviour.
- `SUMMARY` (read): compact filter of `msg_id`s the peripheral holds or has seen recently. A Bloom filter for 256 ids at about 1 % false positives is about 300 bytes (about 9.6 bits/id), so one read at MTU 185 (with offset reads, like `IDENTITY`). A Golomb-coded set is smaller; Bitchat uses GCS filters for its history sync [R6]. Anti-entropy with summaries is the classic epidemic-replication technique [R7]. A false positive means one peer misses one copy, and other paths cover it.
- The central then pushes only frames that are *not* in the peer's summary, and adds those peers to `sent_to` immediately.
- `OUTBOX` (notify): after the central writes its own `SUMMARY`-equivalent (or its `user_id`), the peripheral notifies frames eligible for the central, using the same chunk format.
  - This **halves connections**, because one connection exchanges in both directions.
  - It fixes the **background-iPhone asymmetry**. A backgrounded iPhone can still scan for Android's UUID advert and connect out [P2][P3]. It can then *pull* its waiting messages instead of waiting for someone to discover it.
- SPEC §3 says "There is no notify/indicate path in v1", so this is a v1.4 SPEC_CHANGE.

### 5.3 Copy count in header byte 5 for `MSG`/`RECEIPT` (rec. 6)
- Byte 5 is `reserved`: "0x00 on send, ignored on receive" (`SPEC.md:122`). Old receivers ignore it and old relays copy it unchanged ("do not change anything else", `SPEC.md:261`), so the change is backward-compatible.
- Binary spray-and-wait: origin sets `copies = L0`. A relay that hands a copy to a non-`dst` peer gives ⌊c/2⌋ and keeps ⌈c/2⌉. At c = 1 it holds the copy for `dst` only [R3].
- **Not for `BCAST`:** the signed bytes are the whole header except `hop_count` (`SPEC.md:287`), so changing byte 5 in transit breaks the signature.
- **Not for `LOC`/pairing:** these are already direct-only.

### 5.4 Adaptive hop limit
- At *low* density (HLL near empty), 2 relays may be too few. Allowing `max_hops = 3` there would help. But v1 receivers drop `max_hops > 2` (`SPEC.md:121`, `SPEC.md:528`), and it changes the "no general mesh" cut.
- Recommendation: do not raise `max_hops` until (a) recs. 1–4 are in and (b) the simulator shows a gain. In dense crowds the binding limit is contact capacity, not hop count.

### 5.5 Connectionless `BCAST` via extended advertising (rec. 8)
- Android 8+ exposes BLE 5 advertising sets (`AdvertisingSet`, `isLeExtendedAdvertisingSupported()`, `isLe2MPhySupported()`, `isLeCodedPhySupported()`) [P4]. A signed `BCAST` (up to 512 B) fits a chained extended advertisement.
- iPhones cannot *send* extended adverts from apps. Reception through CoreBluetooth of extended adverts on LE 2M is reported to work but *inconsistently* on recent iPhones. Coded PHY is not discoverable from iOS apps [P5][P7].
- So this suits **organizer beacons and Android phones as broadcasters**, with GATT `BCAST` kept as the universal path. It needs an advert format spec and a dedup rule shared with the GATT path (same `msg_id`).

### 5.6 What we considered and do *not* recommend
- **PRoPHET-style delivery predictability [R4]:** it needs per-pair encounter histories exchanged on contact. Festival encounter patterns are short and dense, and friends usually stay together, so the value over "dst first + copy budget" is unproven. Revisit if the simulator shows a gain. **[opinion]**
- **Connected-dominating-set / backbone election among phones:** it needs topology knowledge and stable neighbours. People move constantly and iOS background limits make phone "backbones" unreliable. Fixed posts (§6) are the realistic backbone. **[opinion]**
- **Network coding / fountain codes:** useful for large objects over lossy broadcast. LinkUp frames are ≤ 512 B and sent reliably over ATT, so the complexity is not justified now. Reconsider if connectionless `BCAST` (§5.5) or images arrive.

---

## 6. Extra hardware

### 6.1 Organizer relay posts: the recommended "besides Bluetooth" option
**What:** a weatherproof box at each stage, FOH tower, bar cluster and entrance. It contains:
- a BLE 5 controller acting as a **LinkUp peer**: always advertising, accepting many concurrent connections, large queue, mounted high (2–4 m) for line of sight over the crowd;
- a **backhaul** to other posts:
  - **(a) Ethernet or Wi-Fi** on the organizer's production network where available. High capacity, no regulatory issue, and the organizer's RF coordinator already plans it.
  - **(b) LoRa 868 MHz** where there is no network.

**How it plugs in, with no phone change:**
- A post is just another LinkUp peer with its own `user_id`. Phone → post A → (backhaul) → post B → phone uses Hop Trace `[A, B]`, which is exactly `max_hops = 2`. A phone→phone→post leg would not fit, so posts should take frames at `hop_count 0`.
- **Worked example** (`max_hops = 2`, relay rules of §2.2):

  | Step | Holder | `hop_count` | Hop Trace | Why |
  |---|---|---|---|---|
  | P originates `MSG` for Q | P | 0 | `[]` | |
  | P → post A (GATT) | A | 0 → relays as 1 | `[A]` | A ≠ dst, 0 < 2, A ∉ trace |
  | A → post B (backhaul) | B | 1 → relays as 2 | `[A, B]` | 1 < 2, B ∉ trace |
  | B → Q (GATT) | Q | 2 | `[A, B]` | hop 2 is offered **only to `dst_id`** = Q, so B pushes it to Q and no one else |

  If P's frame first reaches a phone R and then post A, A receives it at `hop_count 1` with trace `[R]` and relays it as hop 2 `[R, A]`. Post B can then no longer relay it (2 = `max_hops`), so the backhaul leg is lost. That is why posts should prefer frames at `hop_count 0`.
- Posts can inject organizer `BCAST` frames for instant site-wide reach, but **posts never sign or re-sign `BCAST`**. They hold no organizer private key. A post only injects frames already signed upstream by the organizer tool (§7), and forwards relayed `BCAST` bytes unchanged apart from the `hop_count` / Hop Trace update every relay makes, which the signature does not cover (`hop_count` is zeroed and the Hop Trace excluded, `SPEC.md:287-288`). A compromised post can therefore drop or delay announcements but cannot forge or alter them.
- To route, posts learn "which post has seen `user_id` X recently" from the connections and `IDENTITY` reads they serve. This is a simple location table shared over the backhaul, so a `MSG` for X is sent only to the posts near X, not flooded.
- Optional SPEC note: a `is_post` flag (§5.1) so phones prefer posts as relays.

**Hardware and rough cost [opinion / retail listings]:**
- An ESP32-S3 + SX1262 LoRa board is about US$18–30 [H3]. A complete post (board, enclosure, antenna, battery or PoE, mounting) is roughly **€60–150 each**. A Linux gateway variant (Raspberry Pi-class + BLE dongles + LoRa module) is roughly **€150–300**.
- About 10–30 posts for a 20 ha site gives a few thousand euros of hardware, plus setup labour. These are estimates, not quotes.
- Concurrent BLE connections per controller vary by chip and stack. Check vendor limits and test under load.

**Risks:**
- Theft and power.
- Posts see plaintext `MSG` bodies, because `MSG` has no end-to-end encryption in v1 (`SPEC.md:10-14`). This must be disclosed, or E2E encryption added before posts carry chat.
- A post that fails becomes a black hole if phones prefer it too strongly. Keep normal phone relaying as the fallback.

### 6.2 Sub-GHz rules in Romania / EU (ISM 863–870 MHz)
Romania applies the EU short-range-device harmonisation (Decision 2006/771/EC and its amendments, e.g. (EU) 2022/180, (EU) 2025/105) [L3]. Equipment is tested to ETSI EN 300 220 [L1][L2]. Common sub-bands, as summarised by TTN from the ETSI/ERC tables [L4]:

| Band (MHz) | Max e.r.p. | Duty cycle |
|---|---|---|
| 863–865 | 25 mW | 0.1 % |
| 865–868 | 25 mW | 1 % |
| 868.0–868.6 | 25 mW | 1 % |
| 868.7–869.2 | 25 mW | 0.1 % |
| **869.4–869.65** | **500 mW** | **10 %** |
| 869.7–870 | 25 mW | 1 % |

Duty cycle is measured over one hour [L2]. Meshtastic's EU_868 region uses the higher-power 10 % slot [H1]. Using these bands is license-exempt for conforming equipment. Check the current ANCOM tables before deployment *(uncertain whether any Romanian national restriction applies; none found)*.

### 6.3 LoRa capacity: why it is a thin backbone **[calc]**
- Airtime for one 100-byte LoRa packet at SF7/125 kHz, CR 4/5, 8-symbol preamble, explicit header, CRC (Semtech formula): Tsym = 1.024 ms; payload symbols = 8 + ⌈(800 − 28 + 44)/28⌉·5 = 158; total ≈ (12.25 + 158) × 1.024 ms ≈ **174 ms**.
- At 10 % duty cycle a post may transmit 360 s per hour, which is **about 2,000 such packets per hour per post** (about 0.57/s).
- The whole 250 kHz slot is shared by all posts. Unslotted ALOHA-like access tops out well below 100 % use. Site-wide, plan for **well under a few packets per second in total**.
- Conclusion: LoRa can carry organizer broadcasts, receipts and a rate-limited share of long-distance friend messages. It cannot carry general chat for tens of thousands of users. Range at festival height is typically hundreds of metres to a few kilometres depending on line of sight *(uncertain; measure on site)*. That is far more than needed for 20 ha. Prefer wired/Wi-Fi backhaul where it exists.

### 6.4 Companion LoRa devices carried by users (Meshtastic-style)
Users pair a pocket LoRa node to their phone over BLE. This is technically proven by Meshtastic, which uses managed flooding with SNR-based rebroadcast delays and next-hop routing for DMs [R5]. But it needs a second device per user (about US$20–40 per node) and its own app protocol, and it shares the same thin 869.5 MHz capacity. Recommend it only for **staff and security teams**, not attendees.

### 6.5 2.4 GHz channel planning with the organizer
- BLE advertising uses channels 37/38/39 (2402, 2426, 2480 MHz), placed between the common Wi-Fi channels 1/6/11. BLE data connections use adaptive frequency hopping.
- Ask the organizer to keep production and back-of-house Wi-Fi on 5 GHz where possible. Avoid wide 40 MHz channels in 2.4 GHz. Know which wireless DMX or other 2.4 GHz show gear is in use near stages.
- Posts should advertise at moderate power and interval. A post shouting at maximum rate adds to the congestion it is meant to bypass. **[opinion]**

---

## 7. Other phone capabilities

| Capability | iPhone (app access) | Android (app access) | iPhone ↔ Android offline? | Background / screen off | Verdict |
|---|---|---|---|---|---|
| BLE legacy adverts + GATT (today) | Yes | Yes | **Yes** | iOS background: UUID moved to overflow area, invisible to Android UUID filters [P2][P3]. Android: filtered scans OK with a foreground service. Unfiltered scans stop at screen-off [P8]. | Keep; it is the only universal path |
| BLE 5 extended advertising | Scan only, inconsistent reports; cannot advertise [P5][P7] | Yes on capable controllers (Android 8+) [P4] | One-way at best | iOS background scanning coalesced | Broadcasters only (posts, Android) |
| LE Coded PHY (long range) | **No** app support; reportedly removed in iOS 14; Apple gives no roadmap [P5][P7] | Capable devices; reports of controller quirks [P4] | **No** | — | Not usable cross-platform |
| LE 2M PHY | Negotiated by iOS, not app-controlled *(uncertain)* | `setPreferredPhy` | Link-level, automatic | — | Free speed-up; no protocol impact |
| L2CAP CoC | iOS 11+ (`publishL2CAPChannel`) | API 29+ | Reported working with *insecure* channels; secure failed in one report [P6] | Follows BLE background rules | Only if bulk data is added |
| Multipeer Connectivity | Yes | No | **No** | Stops advertising and disconnects in background [P9] | Not suitable |
| Wi-Fi Aware (NAN) | iOS 26+ framework, pairing required [P10][P11] | Android 8+, hardware-dependent [P12] | **Reported broken / unconfirmed** in developer threads as of 2025–2026 [P11][P13] | Pairing UX unsuitable for strangers | Time-boxed spike only |
| Wi-Fi Direct | No public app API | Yes | No | — | Not suitable |
| Google Nearby Connections | iOS library exists; offline iOS↔Android limited to slow BLE per maintainers' discussion [P14] | Yes | Slow (BLE) | — | No advantage over our own BLE stack |
| UWB | Nearby Interaction: ranging only, no app data channel | Ranging only | No data | Foreground | Localization only (see `docs/research/uwb-localization.md`) |
| NFC | No P2P with Core NFC; EEA HCE needs an entitlement [P15] | HCE/reader | No practical P2P | Tap only | At most tap-to-pair, which QR already covers |
| Audio / ultrasound modem | Mic + speaker | Mic + speaker | Yes (foreground) | Mic in background restricted | About 8–16 B/s [P16] *(uncertain)*; unusable near stages |

---

## 8. Suggested sequencing

1. **Rec. 0** (instrumentation + simulator). Gather real logs at the next multi-phone test.
2. **Recs. 1–2** behind a feature flag on both platforms, with parameters from the simulator. Add a SPEC note: relayed frames MAY be rate-limited per local policy.
3. **v1.4 SPEC_CHANGE** for recs. 3 + 4 together. Both touch discovery and session setup. Add fixtures for the new `SUMMARY` and `OUTBOX` formats.
4. **Relay-post pilot**: 3–5 posts on a test field. Wired/Wi-Fi backhaul first, LoRa second.
5. Wi-Fi Aware interop spike only after Apple/Android interop reports turn positive.

## 9. Open questions / uncertainties

- Real per-connection cost (connect → identity → MTU → write) on mid-range Android and iPhones in a crowded 2.4 GHz band. None of the cost estimates above are measured.
- How many local-name bytes an iOS foreground advertiser can send, and whether Android reliably receives them via scan response.
- Whether iOS background scanning finds Android peers fast enough for the pull model (rec. 4) to deliver in useful time.
- iPhone extended-advertising reception reliability on current iOS.
- Concurrent-connection limits of candidate relay-post controllers under load.
- Whether any ANCOM-specific rule changes the EU 869.4–869.65 MHz conditions.

---

## 10. Sources

**Routing and dissemination**
- [R1] S.-Y. Ni, Y.-C. Tseng, Y.-S. Chen, J.-P. Sheu, "The broadcast storm problem in a mobile ad hoc network", MobiCom '99, pp. 151–162 (cited via https://arxiv.org/pdf/1509.08665).
- [R2] RFC 6206, The Trickle Algorithm: https://www.rfc-editor.org/rfc/rfc6206 · adaptive suppression variant: https://arxiv.org/pdf/1509.08664
- [R3] Spyropoulos, Psounis, Raghavendra, "Spray and Wait", ACM SIGCOMM WDTN 2005, pp. 252–259: https://dblp1.uni-trier.de/rec/conf/sigcomm/SpyropoulosPR05.html
- [R4] RFC 6693, PRoPHET: https://www.rfc-editor.org/rfc/rfc6693
- [R5] Meshtastic mesh algorithm (managed flooding, next-hop DMs): https://meshtastic.org/docs/overview/mesh-algo/
- [R6] Bitchat whitepaper (TTL, jitter, fanout subsetting, courier copy budget, GCS sync): https://github.com/permissionlesstech/bitchat/blob/main/WHITEPAPER.md
- [R7] Demers et al., "Epidemic algorithms for replicated database maintenance", PODC 1987 (anti-entropy; classic reference, not re-fetched).

**BLE density studies**
- [B1] Ghamari et al., collision model for BLE advertising: https://centaur.reading.ac.uk/78467
- [B2] Capture effect in BLE advertising: https://hal-imt-atlantique.archives-ouvertes.fr/hal-03165168
- [B3] Nikodem & Bawiec, experimental evaluation of advertisement-based BLE: https://pmc.ncbi.nlm.nih.gov/articles/PMC6983080 · Zachariah et al.: https://www.eecs.berkeley.edu/~prabal/pubs/papers/zachariah22reliable.pdf

**Platforms**
- [P1] Apple, Core Bluetooth background processing / advertising keys (see `docs/research/ios-ble-background-restoration.md` for the full list)
- [P2] Apple, `CBAdvertisementDataOverflowServiceUUIDsKey`: https://developer.apple.com/documentation/corebluetooth/cbadvertisementdataoverflowserviceuuidskey · forum: https://developer.apple.com/forums/thread/837516
- [P3] Herald project, iOS/Android background interop notes: https://theheraldproject.github.io/bluetooth/os · https://theheraldproject.github.io/design/protocol
- [P4] Android, BLE advertising (Bluetooth 5, PHY capability checks): https://source.android.com/docs/core/connect/bluetooth/ble_advertising · Coded PHY scan issue: https://issuetracker.google.com/issues/148487283
- [P5] Apple forums: Coded PHY roadmap (Apple: no roadmap to share): https://developer.apple.com/forums/thread/804458 · Coded PHY removed in iOS 14: https://www.developer.apple.com/forums/thread/665542
- [P6] Apple forums, L2CAP iOS↔Android: https://developer.apple.com/forums/thread/675960 · Android API 29 L2CAP: https://developer.android.com/sdk/api_diff/29/changes/android.bluetooth.BluetoothAdapter
- [P7] Apple forums, extended advertising scanning: https://developer.apple.com/forums/thread/131506 · https://developer.apple.com/forums/thread/778703
- [P8] Android, Find BLE devices / `BluetoothLeScanner`: https://developer.android.com/develop/connectivity/bluetooth/ble/find-ble-devices
- [P9] Apple, Multipeer Connectivity: https://developer.apple.com/documentation/multipeerconnectivity · https://developer.apple.com/forums/thread/836124
- [P10] Apple, Wi-Fi Aware framework: https://developer.apple.com/documentation/wifiaware · Heise on EU-mandated Wi-Fi Aware: https://heise.de/-10446649 · MacRumors: https://www.macrumors.com/2025/06/21/ios-26-adding-two-new-wi-fi-features/
- [P11] Apple forums, Wi-Fi Aware iOS 26 ↔ Android: https://developer.apple.com/forums/thread/790195 · pairing required: https://developer.apple.com/forums/thread/791628
- [P12] Android, Wi-Fi Aware overview: https://developer.android.com/develop/connectivity/wifi/wifi-aware · AOSP: https://source.android.com/docs/core/connect/wifi-aware
- [P13] Apple forums, interop test call (Sep 2026, untested): https://developer.apple.com/forums/thread/845528 · pairing failure: https://developer.apple.com/forums/thread/801280
- [P14] Google Nearby: https://developers.google.com/nearby · iOS/Android discussion: https://github.com/google/nearby/discussions/2447
- [P15] Apple, HCE in the EEA: https://developer.apple.com/support/hce-transactions-in-apps · https://developer.apple.com/forums/thread/773423
- [P16] ggwave data-over-sound: https://github.com/ggerganov/ggwave

**Regulation and hardware**
- [L1] ETSI EN 300 220 series: https://www.etsi.org/deliver/etsi_EN/300200_300299/3002200302/01.01.01_30/en_3002200302v010101v.pdf
- [L2] ERC/DEC/(01)04 annex via CEPT EFIS: https://efis.cept.org/adhoc_grabber.jsp?annex=10 · duty-cycle definition: https://www.satel.com/wp-content/uploads/2017/01/FAQ-0034_SATELLINE-868-.-869MHz-frequency-range-duty-cycle-limitation_V1.00_ENG.pdf
- [L3] Commission Implementing Decision (EU) 2022/180: https://www.efta.int/eea-lex/32022d0180 · (EU) 2025/105: https://eur-lex.europa.eu/eli/dec_impl/2025/105/oj
- [L4] TTN, regional limitations of RF use (EU sub-band table): https://www.thethingsnetwork.org/docs/lorawan/regional-limitations-of-rf-use/
- [H1] Meshtastic radio settings (EU_868, 10 % duty cycle): https://meshtastic.org/docs/overview/radio-settings
- [H2] Rokland Meshtastic kits: https://store.rokland.com/collections/meshtastic-starter-kits-boards
- [H3] Heltec LoRa boards: https://heltec.org/product-category/lora/meshtastic/
