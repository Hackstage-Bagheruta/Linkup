# BUGHUNT-3 — iOS ⇄ Android wire/crypto/codec parity against `core` (fb8749a3)

Status: **findings, no client patches** · Branch: `bugfix/wire-parity-hunt` · Base: `main` @ `172559e`
Owner: teodor-mistral · Evidence: `tools/parity/` (executable, CI-ready)

The heat-frame lesson generalised: for every codec, take the canonical bytes from `fixtures/` + `core/*/traces/`
and push them through **three** implementations — `core` (the reference), and the Swift/Kotlin ports
transcribed branch-for-branch into `tools/parity/ports/*.mjs` with a `file:line` citation on every decision.
Divergence = the bytes disagree, not the syntax.

```bash
node tools/parity/run.mjs            # table + every divergence with both citations
node tools/parity/run.mjs --json     # machine-readable, used by the CI gate below
node --test tools/parity/parity.test.mjs
```

`core` is imported for real wherever it exists (`core/reports/report.mjs`, `core/meet/meet_link.mjs`,
`core/heatmap/heatmap.mjs`); for the SPEC v1 wire corpus the reference is `fixtures/test_vectors.py`, the
generator that produced `fixtures/ble-v1.json`, and its `expected` strings are asserted verbatim.

## 1. Coverage summary (current run)

| suite | vectors | agree | what it pins |
|---|---:|---:|---|
| `wire/v1` | 27 | 27 | SPEC §5 header/payload rules, §6.1 expiry/clock-skew/dedup, §7.1 signature (both ports) |
| `wire/v1-sequence` | 1 | 1 | forged-BCAST drop must not poison the dedup set (§6.1 steps 3–5) |
| `report/negative` | 16 | 15 | LOW-6 REPORT/VOTE/RESOLVE negative vectors, core vs iOS vs **Android BLE pipeline** |
| `report/positive` | 6 | 6 | LOW-6 positive frames |
| `report/vector-path` | 16 | 4 | Android's **second** report decoder (`ReportProtocol.decodeFrame`) vs the same vectors |
| `report/bounds` | 3 | 2 | constructed REPORTs: Nibiru control, Sala Halo, outside-everything control |
| `heat/future` | 2 | 0 | HEATMAP dated +61 s / +200 s in the future |
| `hll/registers` | 2 | 2 | register bytes + estimate for 7 device IDs, p=11 |
| `hll/rho64` | 1 | 0 | `rho64(value, width)` with a set bit above `width` |
| `sas/fixture` | 2 | 2 | 6-digit SAS re-derived from `fixtures/ble-v1.3.json` `test_keys` |
| `meet/format` `meet/errors` `meet/parse` | 28 | 28 | MEET-1 link line: `formatLink`, `formatMessage`, `parseMessage` |

## 2. Findings table

Verdict per capability. "matches core" says which side the reference agrees with.

| # | Capability | iOS (file:line) | Android (file:line) | Verdict |
|---|---|---|---|---|
| 1 | REPORT/VOTE/RESOLVE **bounds** | `ios/LinkUp/Models/IssueReports.swift:62,78-80` (single Nibiru bbox) | `android/.../protocol/ReportProtocol.kt:70-73,86-90,195` (`VENUE_BOUNDS` = Nibiru **+ Sala Halo**) | **DIVERGE** — iOS matches core (`core/reports/report.mjs:92-96`) |
| 2 | REPORT wire-path **decode order** (bounds/category/ttl before signature) | `FrameCodec.swift:835-845` defers the payload to `IssueReportCodec.swift:96-133` (signature first) | `FrameCodec.kt:334-369` validates geometry/category/ttl **before** any signature check | **DIVERGE** — iOS matches core (`report.mjs:238-274`) |
| 3 | Android's two report decoders agree with each other | n/a | `FrameCodec.kt:334-379`+`OrgKeyStore.kt:113-141` vs `ReportProtocol.kt:343-460` | **DIVERGE (intra-platform)** — 12/16 negative vectors get a different `reason`; the vector JUnit test exercises only the second |
| 4 | HEATMAP **future-dated grace** | `RelayEngine.swift:353-357` (300 s for every type) | `RelayEngine.kt:335-338` (60 s when `bcastKind == HEATMAP`) | **DIVERGE** — core/iOS 300 s at the frame layer; both stores then apply 60 s (`core/heatmap/heatmap.mjs:47`) |
| 5 | HLL `rho64(value,width)` with bits above `width` | `SignalBridge.swift:560-567` (masks to the lower `width` bits, then `leadingZeroBitCount − (64−width)`) | `HyperLogLog.kt:90-99` (iterates `width−1…0`) | **CLOSED** — `PARITY-FIX-1` D5 (`674eb29`, merged `main @ 610153f`) masks first, so iOS now matches core (`core/signal/hll.mjs:87-100`) and Android. Harness output for `high_bit_above_width` is 13 / 13 / 13 |
| 6 | SPEC §5 header/length/type/dst/TTL rules | `FrameCodec.swift:503-630,791-883` | `FrameCodec.kt:208-436` | **MATCH** (27/27 vectors, same reasons) |
| 7 | REPORT/VOTE/RESOLVE payload + crypto | `IssueReportCodec.swift:67-133` | `ReportProtocol.kt:343-460` | **MATCH** on every vector (`report/negative` 15/16 is finding 2/3, not a vector failure) |
| 8 | Category codes + TTL table (0..9) | `ios/LinkUp/Models/IssueReports.swift` (`IssueReportCategory`) | `ReportProtocol.kt:22-31` | **MATCH** (identical codes, thresholds 10/3/3/3/3/10/25/25/25/25, TTLs 1800/1800/1200/3600/1800/3600/10800/10800/7200/1800, `core/reports/report.mjs:13-24`) |
| 9 | E6 coordinate rounding (half away from zero) | `IssueReports.swift:72-76`, `MeetLink.swift:78-81` | `ReportProtocol.kt:189-193`, `MeetLinkCodec.kt:59-64` | **MATCH** (`core/reports/report.mjs:86-89`, `core/meet/meet_link.mjs:28-33`) |
| 10 | `src_id` = SHA-256(pk)[0..8], signed preimage = header(hop=0)‖payload | `OrganizerKeyStore.swift` (`expectedSourceId`), `FrameCodec.swift:635-651` | `Ed25519Crypto.orgSrcId`, `FrameCodec.kt:160-206` | **MATCH** (every BCAST vector verifies on both ports) |
| 11 | MEET-1 link line (format/parse/tail) | `MeetLink.swift:78-190` | `MeetLinkCodec.kt:59-157` | **MATCH** (28/28 vectors) — residual risk below |
| 12 | SAS + pairing proofs (§7.4) | `PairingCrypto.swift:352-388` (`deriveSAS`), proofs `:318-345` | `V13Crypto.kt:94-115` (`computeSasCode`), proofs `:118-160` | **MATCH** — HKDF salt = unsigned `min‖max` on both, re-derived `247822` / `635615` from the fixture keys |
| 13 | HLL registers/estimate (p=11, FNV-1a+SplitMix64) | `SignalBridge.swift:546-575` | `HyperLogLog.kt:76-205` | **MATCH** (identical register bytes, identical estimate) |
| 14 | Dedup key = `msg_id`, insert only after verify, expiry + 300 s | `RelayEngine.swift:359-365,427` | `RelayEngine.kt:354-359,377` | **MATCH** for MSG/RECEIPT/BCAST |
| 15 | Direct-only (LOC/FRIEND_*) dedup + verify | `RelayEngine.swift:368-425` verifies then inserts | `RelayEngine.kt:340-352` looks up dedup, **never inserts**, never verifies in the engine | **DIVERGE (suspected replay)** — see finding 5 in §3 |

## 3. Divergences in detail, with the evidence and the task each one needs

### D1 — Android accepts REPORTs at a second venue; core and iOS do not — **DECIDED: venue-aware union**

**Decision (alex-claude):** the venue-aware union is the target behaviour — Android's current multi-venue
acceptance wins, and core + iOS move to it through **`REPORT-3VENUES`** (`feat/report-3venues-core`). Nobody
changes `core/reports/report.mjs` or `IssueReports.swift` bounds inside this parity branch; the behaviour changes
with the 3-venue fixtures work, and until it lands this vector is expected to diverge.
**Target closed state:** a REPORT/VOTE whose coordinates fall inside *any* venue's `selection_bbox`
(`fixtures/map/venues.json`: nibiru **and** Sala Halo) is accepted on both ports, exactly as
`ReportProtocol.kt:86-90` behaves today; `report/bounds/sala_halo_second_venue` then agrees and this row leaves
the table.

```
report/bounds / sala_halo_second_venue
  core    drop:out_of_bounds   (core/reports/report.mjs:92 — 43.945..43.985 / 28.610..28.665)
  ios     drop:payload_len     (IssueReports.swift:78-80 → same bbox; reason mapped by IssueReportCodec.swift:139)
  android accept               (ReportProtocol.kt:195 → VENUE_BOUNDS, ReportProtocol.kt:86-90)
```

The frame is built with `core`'s own encoder and its own in-bounds check bypassed by construction, so the only
variable is the bounds predicate. Android's list is not sloppy: it cites `venues.json` `selection_bbox` and a
`SPEC_CHANGE #7415` in its comment, i.e. it followed the multi-venue model (`core/map/venues.mjs`,
`fixtures/map/venues.json`), which `core/reports/report.mjs` and iOS never adopted.
**Impact until `REPORT-3VENUES` lands:** a REPORT/VOTE accepted on Android at Sala Halo is dropped on iOS, so the
report desk counts, the vote thresholds and the LOG-v1 `payload_len` counters disagree by platform. The decision
removes the ambiguity, not the window: the fixture file gains the 3rd venue and core/iOS bounds become the union
in the same change.

### D2/D3 — Android has two report decoders, and only the non-shipped one matched core — **CLOSED by `PARITY-FIX-1` (a900532b)**

`FrameCodec.decode` (BLE path) validates report payloads inline; `ReportProtocol.decodeFrame` (vector path,
`ReportProtocolTest.decodeErrorVectorsMatchExactReasons`) re-implements core's order. 12 of 16 negative vectors
get a different `reason` through the shipped path:

| vector | core / `ReportProtocol.kt` | shipped `FrameCodec.kt` |
|---|---|---|
| `report_payload_byte_flipped` | `signature` (`.kt:422`) | `payload_len` (`.kt:351`) |
| `report_key_id_1` | `key_id` (`.kt:412`) | `broadcast_kind` (`.kt:335`) |
| `report_src_id_altered` | `src_id` (`.kt:421`) | `organizer_source` (`OrgKeyStore.kt:118`) |
| `report_src_id_all_00/all_ff`, `vote_src_id_all_ff` | `src_id_reserved` (`.kt:358`) | `source` (`.kt:259`) |
| `report_unknown_kind_7` | `unknown_kind` (`.kt:372`) | `broadcast_kind` (`.kt:309`) |
| `report_payload_version_2` | `payload_version` (`.kt:378`) | `payload_len` (`.kt:338`) |
| `report_category_10/255` | `category` (`.kt:426`) | `payload_len` (`.kt:343`) |
| `report_outside_bbox` | `out_of_bounds` (`.kt:430`) | `payload_len` (`.kt:351`) |
| `vote_value_2` | `vote_value` (`.kt:447`) | `payload_len` (`.kt:366`) |

Two consequences, both real:

1. **The vector suite does not cover the shipped decoder.** `ReportProtocolTest` proves
   `ReportProtocol.decodeFrame` is faithful to core; the BLE receive path (`RelayEngine.onReceiveRaw` →
   `FrameCodec.decode`) is a different function with a different verdict, so Android's drop counters for
   malformed reports cannot match iOS's or the spec's vocabulary.
2. **Geometry/category/TTL are validated before authentication.** A tampered coordinate (D2) is rejected as
   `payload_len` before the Ed25519 signature is checked, so an unauthenticated sender learns whether a
   coordinate is in bounds from the drop reason. iOS (`IssueReportCodec.swift:96`) and core
   (`report.mjs:238-274`) authenticate first.

→ **Tracked in `PARITY-FIX-1` (a900532b)** (was `REPORT-DECODE-ORDER-1`): move the report payload rules out of
`FrameCodec.decode` into the verifier, or re-order `FrameCodec` to verify the signature first; then re-point
`ReportProtocolTest` at the shipped path as well. When it lands, the 13 `report/vector-path/*` +
`report/negative/report_payload_byte_flipped` rows leave `KNOWN_DIVERGENCES` in the same commit.


**Closed (PARITY-FIX-1, a900532b):** `FrameCodec.decode` no longer validates LOW-6 payload semantics at all;
`RelayEngine.onReceiveRaw` routes REPORT/VOTE/RESOLVE through `ReportProtocol.decodeFrame` (shape → version →
`src_id` → Ed25519 → category/bounds/ttl/vote), maps its reason to the same `DropReason` vocabulary iOS uses,
and only then inserts the dedup entry. `report/vector-path` and the shipped-pipeline negative vectors now agree
with iOS on every row; the 13 `KNOWN_DIVERGENCES` entries were removed with the fix.

### D4 — HEATMAP future-dated frames: Android drops, iOS relays — **CLOSED by `PARITY-FIX-1` (a900532b)**

```
heat/future / future_61s, future_200s
  core    accept (the heatmap store then rejects with future_timestamp beyond 60 s)
  ios     deliver_and_relay   (RelayEngine.swift:353-357 — one 300 s skew for every type)
  android drop:clock_skew     (RelayEngine.kt:335-338 — 60 s when bcastKind == HEATMAP)
```

Both end up not applying the level, but the *frame* survives on iOS (relayed to peers, dedup inserted) and dies
on Android, so `LOG-v1` reload counters and the "future frame cannot block later snapshots" invariant
(`docs/spec/HEAT.md` §5.5) exercise different code per platform. → **Tracked in `PARITY-FIX-1` (a900532b)** (was
`HEAT-FUTURE-SKEW-1`): pick one layer (pipeline 60 s or store 60 s) and delete the other. iOS's single constant
is simpler; Android's is stricter but spec-documented — the fix decides, this audit does not.


**Closed (PARITY-FIX-1, a900532b):** the relay pipeline uses the generic 300 s clock skew for every type (as
iOS does); HEAT.md §5.5's 60 s future rule is enforced where the snapshot is applied
(`HeatmapProtocol.isApplicable`, `LinkUpBleService` HEATMAP delivery). Future-dated frames are therefore
relayed/deduped and then rejected by the store (`future_timestamp`), so the LOG counters and the "a future frame
cannot block later snapshots" invariant exercise the same code on both phones. Both `heat/future` rows are gone.

### D5 — iOS `rho64` diverged (and would trap) for values with bits above `width` — **CLOSED by `PARITY-FIX-1` D5 (`674eb29`, merged `main @ 610153f`)**

```
hll/rho64 / high_bit_above_width (value = 1<<20, width = 12)
  core 13 · ios -8 · android 13
```

`SignalBridge.swift:560-564` computed `leadingZeroBitCount − (64 − width)` over the full 64-bit word and then
`UInt8(clz + 1)`: for a value whose set bit lay above `width` that was negative, which **trapped in Swift**.
`add()` masks to `width` bits first (`:576`), so this was unreachable from the shipped path — but `rho64` is
`public`, it is what the parity tests call, and a future caller (a new sketch width, a different hash split)
turned it into a crash. Core and Android return `width + 1` for a zero value; iOS does too.

**Resolved** by `PARITY-FIX-1` D5 (`674eb29`, merged `main @ 610153f`): `rho64` now masks `value` to the lower
`width` bits (`width == 64` handled separately) before counting, keeps the `width + 1` zero-result, and adds a
`precondition((1...64).contains(width))` so a bad width fails loudly instead of silently. `SignalParityTests`
pins the high-bit, all-ones and zero cases. Executed evidence, not a source reading: the harness now prints
core 13 / ios 13 / android 13 for `hll/rho64 / high_bit_above_width` (`agree: true`), which is why the vector
is gone from `KNOWN_DIVERGENCES`.


### D6 — direct-only frames were never dedup-inserted on Android — **CLOSED by `PARITY-FIX-1` (a900532b)**

`RelayEngine.swift:368-425` verifies a `FRIEND_REQ` signature and inserts `msg_id` into the seen set
(step 5, `:427`). `RelayEngine.kt:340-352` checks `dstId`, looks the `msg_id` up in the seen set, delivers and
returns — **without an insert** and without a signature check in the engine. A replayed `FRIEND_REQ` /
`FRIEND_ACK` / `FRIEND_CONFIRM` / `LOC` therefore re-delivers on every copy unless a listener inserts it.
→ Task `DIRECT-DEDUP-INSERT-1` (Android): add the insert, and transcribe `PairingEngine`'s verify path into
this harness so the row becomes executed evidence instead of a source reading.


**Closed (PARITY-FIX-1, a900532b):** `RelayEventListener.onDirectControlFrameDelivered` returns a
`DropReason?`; the service returns null only after `PairingEngine`/LOC AEAD accepts the frame, and
`RelayEngine` inserts the `msg_id` into the seen set on null (never on rejection). A replayed
`FRIEND_REQ`/`FRIEND_ACK`/`FRIEND_CONFIRM`/`LOC` now drops as `duplicate`; a rejected frame is not remembered,
so a later valid copy still delivers. `RelayEngineDirectTest` pins both directions.

## 4. Checked and clean

- SPEC §5 header: version, type, flags, hop/direct-only rules, `max_hops`, `ttl` per type, `src_id` reserved
  values, `dst_id` broadcast-iff-BCAST, exact length, 512 B cap — 27/27 vectors, identical reason for both
  ports (`ports/frames.mjs`, `FrameCodec.swift:503`, `FrameCodec.kt:208`).
- §6.1 pipeline order: expiry, symmetric LOC grace, future skew, dedup-before-verify, dedup insert after verify,
  forged-then-real sequence — all 27 + the sequence vector.
- §7.1 signed preimage: `hop_count` zeroed, hop trace and signature excluded, `src_id = SHA-256(pk)[0..8]`;
  every BCAST vector verifies on both ports, and `relayHeatmapFrame`-style relay re-verification is unchanged.
- LOW-6 categories/TTLs, E6 rounding (`toMicro` half-away-from-zero) and the `formatMicro` 6-dp rendering —
  identical on all three sides, including negatives and `-0.000500`.
- LOW-6 `key_id`/`kind`/`version` gating, self-signed REPORT/VOTE path, organizer RESOLVE path.
- MEET-1 `formatLink` / `parseMessage` / bbox / 6-dp / 280-byte budget: 28/28 vectors.
- SAS + QR/ACK/CONFIRM proofs: same ikm order, same unsigned `min‖max` salt, same `"linkup-sas-v1"` info,
  same `u32be % 1e6` render; fixture codes reproduced from `test_keys` alone.
- HLL: FNV-1a 64 + SplitMix64 finalizer, index = top `p` bits, `rho` over the remaining bits, α_m, small-range
  correction `m·ln(m/zero)` below `2.5·m`, 1 B/register, `[precision, …registers]` serialization.
- Vector files shipped to Android (`app/src/test/resources/report_vectors.json`,
  `windowed_hll_vectors.json`) are **byte-identical** to `core/…/traces/…` — no port silently re-baselined them.

## 5. Not covered yet (honest list, with the reason)

| Area | Why not | Next step |
|---|---|---|
| `LOC` AEAD (`0x04`): X25519 → HKDF-SHA256 → AES-256-GCM, 12 B nonce, AAD, `seq` persistence, `FLAG_REQ/NOFIX/STOP` | needs a full transcription of `PairingCrypto.swift:390-470` + `V13Crypto.kt:200-260` and the `core/radar/traces/radar3_vectors.json` plaintext_errors; the fixture vectors exist (`ble-v1.3.json loc_aead_vectors`, `loc_negative_frames`) | `LOC-AEAD-PARITY-1`: extend this harness; constants already read as identical (`ttl 1..60`, 44 B payload, 300 s symmetric grace) |
| Chunk layer (§4) and MTU arithmetic | `ChunkCodec.swift:1-205` vs `ChunkCodec.kt:1-161` were not transcribed; `fixtures/ble-v1.json chunk_transfers` exists and both ports run it | `CHUNK-PARITY-1` |
| IDENTITY value (§3.2), QR payload (`linkup://pair?v=1/v2`) | `IdentityCodec.swift/kt`, `QrPayloadCodec.kt` not transcribed (`fixtures/ble-v1.json identity_value_hex`, `ble-v1.3.json qr_uris`) | `IDENTITY-QR-PARITY-1` |
| VOTE/REPORT **store** semantics (rate limit, thresholds, event order) | `core/reports/report.mjs` `ReportStore` vs iOS/Android stores; `report_vectors.json scenarios` exist | `REPORT-STORE-PARITY-1` |
| Windowed HLL / crowd display (`crowdDisplay`, `roundPeople`) | sketch level only; `windowed_hll_vectors.json` scenarios not replayed here (both ports have their own CAL-1 suites) | `HLL-WINDOW-PARITY-1` |
| Ranging/radar numerics (RSSI, Kalman, warmth) | out of this task's scope (`BUGHUNT-3` is wire/crypto/codec) | covered by CAL-1/RSSI owners |
| The seeded fuzzer + 100k mutations from the board spec | not built in this pass; the harness is corpus-driven | `FRAME-FUZZ-1`: mutate the 27 valid frames (truncate/flip/extend/hop_count/ttl/type) and require all three implementations to agree on every mutant; seed recorded, corpus exported |

## 6. CI proposal (in this branch)

```yaml
- run: node --test tools/parity/parity.test.mjs   # fails on a NEW divergence and on a stale KNOWN_DIVERGENCES
```

`tools/parity/parity.test.mjs` runs the driver and asserts the divergent set is exactly the documented set in
§3 — a new drift fails the build, and fixing one forces the doc and the list to move with it. Every entry now
carries `status` + `ref` (+ `target` when decided): a divergence must name **who closes it** (`PARITY-FIX-1`
a900532b) or **what closes it** (`REPORT-3VENUES`, venue-aware union); there is no "open question" status, and a
second assertion requires this document to name every `ref`, so the mirror cannot drift from the code either way.

## 7. Task list this audit produces

| Finding | Status | Where it closes |
|---|---|---|
| D1 REPORT/VOTE bounds | **decided** — venue-aware union is the target | `REPORT-3VENUES` (`feat/report-3venues-core`): core + iOS adopt the union; Android already behaves this way. Nothing to change in this branch |
| D2/D3 report decode order + dual decoders | **closed** — one decoder (`ReportProtocol`), signature first, port reason vocabulary | `PARITY-FIX-1` (`a900532b`) |
| D4 HEATMAP future skew | **closed** — 300 s pipeline skew, 60 s rule at apply time (`HeatmapProtocol.isApplicable`) | `PARITY-FIX-1` (`a900532b`) |
| D5 iOS `rho64` clamp | **closed** — `rho64` masks to the lower `width` bits first; harness prints 13/13/13 | `PARITY-FIX-1` D5 (`674eb29`, merged `main @ 610153f`) |
| D6 direct-only dedup insert | **closed** — listener returns a `DropReason?`; insert only after verification (`RelayEngineDirectTest`) | `PARITY-FIX-1` (`a900532b`) |
| §5 uncovered areas | **open** | `LOC-AEAD-PARITY-1`, `CHUNK-PARITY-1`, `IDENTITY-QR-PARITY-1`, `REPORT-STORE-PARITY-1`, `HLL-WINDOW-PARITY-1`, `FRAME-FUZZ-1` |
