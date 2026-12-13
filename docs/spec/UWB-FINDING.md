# UWB-FINDING — one ladder, five pairs, and the refusals that make them honest

Task **f7452fb1**. Spec only: no app code, no wire change, nothing merged. This document is the plan a
port can be assigned from — it says which source answers *which quantity*, for *which pair of phones*, with a
declared σ and a named refusal for every case where the quantity is not available. It is downstream of
`docs/spec/FIND-COMPASS.md` (the arrow contract, FROZEN), `docs/research/RANGING-SOURCES.md` (what the radios
can measure, `ea8b27f`), `docs/SPEC.md` Appendix R (the `RANGE 0x08` carrier, `01c9833`) and
`tools/ranging/motion_bearing_sim.mjs` (the distance→bearing solver, corrected multi-start version `39d7fbb`).

Status of the pieces, so nobody has to guess:

| Piece | Where it stands | Effect on this spec |
|---|---|---|
| `FIND-COMPASS` modes, strings, hysteresis | **shipped + vectors, frozen** | consumed verbatim, **not extended** (§6.5) |
| `RANGE 0x08` (Appendix R + `core/ranging`) | **DRAFT, not normative**; `0x08` is "Other → drop" in `docs/SPEC.md` §5.1 today | the token path is **blocked on the lead's yes/no** (§3.3); everything else proceeds without it |
| distance→bearing solver | simulation only; corrected version lives on `feat/rtt-motion-bearing-sim` (`39d7fbb`), **local, unpushed** | numbers adopted in §5.3; the solver itself is Slice A work (§4.1) |
| Android UWB / RTT / BLE-CS | **nothing built**. `android/` has no `UwbManager`, no `RangingManager`, no `android.hardware.uwb` gate | all four Android rows are greenfield (§2.2) |
| iOS UWB | transport built, **inert**: `AppState.swift:815` passes `exchange: nil`, and the capability gate checks `supportsPreciseDistanceMeasurement` only — **not** `supportsDirectionMeasurement` | one-line gate defect named in §4.2 |

**The rule underneath everything:** *a source may only be used for the quantity it actually measures.*
A range is a distance. Distance-only UWB is not a bearing. RSSI is a bound, never a distance. A direction is
either measured by hardware or produced by a geometry solve that is allowed to refuse.

---

## 0. Summary — the ladder, and the one thing each source may not do

| # | Source | Measures honestly | Declared σ / interval | May feed | Must refuse with | Refuses when |
|---|---|---|---|---|---|---|
| **S0** | **UWB** (NI peer / FiRa) | distance; direction **only where the hardware reports angles** | distance 0.3 m LOS; direction quality = whatever the OS reports | bearing (if and only if a direction sample exists and is fresh), distance, precision label | `uwb_direction_missing` · `uwb_distance_unavailable` | no direction sample · distance `nil` · angle stale · LOS lost |
| **S1** | **Wi-Fi NAN-RTT distance + walk/turn** (Android only) | distance 2 m; **bearing only as a solved geometry** after a turn | distance 2.0 m; bearing σ from the fit, gated ≤ 10° | distance; bearing **only** with a non-ambiguous solve and a measured turn | `insufficient_motion` · `ambiguous_geometry` | walk too short, no turn, two basins fit, fit σ > 10° |
| **S2** | **GPS** | the device's own position, and therefore a bearing **only** when `d > 2u` | `u` = OS-reported accuracy; bearing σ = `atan(u/d)` | bearing (gated), distance, fallback position | `gps_geometry_unresolved` · `gps_accuracy_exceeded` · `rssi_contradicts_gps` | `d ≤ 2u` · either accuracy > 20 m · F1 contradiction |
| **S3** | **BLE RSSI** | **an upper bound on distance. Nothing else. Ever.** | an *interval* (`rssiUpperBoundM`), not a Gaussian | proximity label ("close by"), warmth trend, one-sided test against a GPS fix | `rssi_only` | always, for direction and for any distance number |
| **S4** | **PDR** (walk track) | short-term *change* in position, to bridge gaps | ~10 % of distance walked, growing; aperture rule `WALK.apertureOpenM` 8.5 m | track continuity **inside** another source's window | `pdr_only` | as a bearing source, ever; as the only source for a distance |

Ordering is not a preference, it follows from the σ column — `RANGING-SOURCES` §5.1 [R]. RSSI sits below GPS
only as a *bound* (it may contradict a GPS fix, §1.2) and never enters an average as a measurement. PDR sits
last because its error grows without bound while its short-term *change* is good.

**What this buys, in one sentence per pair:**

- **iPhone ↔ iPhone**: sub-metre distance always; an arrow when NI reports a direction, "direction unknown"
  when it does not — and in a crowd, most of the time it does not [D].
- **Android ↔ Android with UWB**: excellent distance, no arrow on any phone that lacks AoA (most of them),
  and the distance is honest enough to print.
- **Android ↔ Android on API 36+ (BLE CS)** or **API 29+ (NAN-RTT)**: a distance, then *a measured bearing
  after a deliberate L-shaped walk* — which refuses roughly as often as it succeeds if the walk is straight.
- **iPhone ↔ Android**: a bound, a trend, and the words "direction unknown". Never an arrow offline, on any
  phone, with today's public APIs (`RANGING-SOURCES` §2.4, §6).

---

## 1. The ladder in detail — declared uncertainty and refusal behaviour per source

### 1.1 What each source is allowed to answer

| Question the UI asks | S0 UWB | S1 RTT+walk | S2 GPS | S3 RSSI | S4 PDR |
|---|---|---|---|---|---|
| "How far is my friend?" | yes, 0.3 m LOS | yes, 2.0 m | yes, ±`u` | **no** — bound only | no (change only) |
| "Which way are they?" | **only** with a direction sample | **only** after a valid turn solve | **only** if `d > 2u` | **never** | never |
| "Are they close?" | yes | yes | yes | yes — this is the one thing it is for | yes, short-term |
| "Are they getting closer?" | yes | yes | yes | yes, as a trend (`FIND-WARMTH`) | yes |

The middle row is the whole product. Every honesty requirement in §6 is a guard on it.

### 1.2 Fusion arithmetic — three rules, and the constants that implement them

Inverse-variance weighting is enough here; a full EKF (`[x,y,vx,vy]`) is only justified once PDR is fused
continuously. `w_i = 1/σ_i²`, `1/σ² = Σ 1/σ_i²` [R].

1. **Only Gaussian sources get a weight.** RSSI contributes *no* term to any average. It is applied as a
   one-sided test — `d_gps > rssiUpperBoundM(rssi)` ⇒ the GPS distance is contradicted (F1) — with the
   existing hysteresis `RADAR6.contradictEnterTicks` 2 / `contradictExitSec` 10.
2. **Staleness inflates σ, it does not freeze it.** `σ_eff² = σ² + (v_max · age)²`, `v_max = 1.4 m/s`. A 5 s
   old UWB sample is a ≥7 m source. "Hold the last angle" is banned by construction — the only hold in the
   system is FIND-COMPASS's 5 s, and it holds an *absolute bearing re-projected onto the current heading*,
   never a stale screen angle (`FIND-COMPASS` REQ-4).
3. **Disagreement is visible, not averaged away.** If two sources differ by more than `3·√(σ₁²+σ₂²)`, render
   the coarser one and mark it "approximate". A confident midpoint between two sources that disagree is what
   produced the field bug where two friends were drawn 100 m apart.

### 1.3 The constant block a port copies — with provenance, never recomputed

Every number below is either already in the codebase, cited from `RANGING-SOURCES`, chosen here with a stated
reason, or explicitly **to be measured**. No port may invent a fourth kind.

| Constant | Value | Provenance | Note |
|---|---|---|---|
| `uwbSigmaM` | 0.3 | `RANGING-SOURCES` §5.1 ([U]/[T3] band 0.1–0.3, conservative end) | **to measure** (§5.1); it is a prior, not a fact |
| `bleCsSigmaM` | 0.15 | vendor-claimed [D] API 36+ both ends | no iOS equivalent |
| `nanRttSigmaM` | 2.0 | vendor-claimed [D] band 1–2, conservative end | **to measure** (§5.2) |
| `uwbDistanceMaxAgeSec` | 1 | chosen here | NI samples arrive at ~Hz; 1 s is already ≥1.4 m of walking |
| `walkBearingMaxSigmaDeg` | 10 | chosen here, from §5.3 tables | p90 ≤ 10° is the arrow-grade cell in every σ column |
| `walkMinLegM` | 4.0 | `RANGING-SOURCES` §3.4(b) | below 4 m the L-walk is not arrow-grade at any σ |
| `walkMinTurnDeg` | 60 | chosen here | a 90° recipe with tolerance; <60° does not break the mirror |
| `pdrSigmaRate` | 0.10 | [T3] literature | fraction of distance walked |
| `pdrApertureOpenM` / `CloseM` | 8.5 / 6.5 | **inherited** `WALK.apertureOpenM`/`CloseM` | Schmitt trigger, already vector-pinned |
| `bearingMaxAccuracyM` | 20 | **inherited** `RADAR6.bearingMaxAccuracyM` | F2 |
| `compassMaxAccuracyDeg` | 45 | **inherited** `RADAR6.compassMaxAccuracyDeg` | F2, inclusive at 45 |
| `rssiBoundTxDbm` / `NMin` / `MarginDb` | −59 / 1.6 / 6 | **inherited** `RADAR6` | F1 `rssiUpperBoundM` |
| `rssiNumberMinM` | 5 | **inherited** `RADAR6.rssiNumberMinM` | F3: never print a number under 5 m |
| `stalenessVMaxMps` | 1.4 | chosen here | §1.2 rule 2 |
| `disagreementSigmas` | 3 | `RANGING-SOURCES` §5.2 | §1.2 rule 3 |

---

## 2. The per-pair truth table — exactly what the UI may show

Read a row as a contract. "Default" is what ships with `WALK_BEARING = false` (see §2.3); "post-walk" is only
reachable when that gate is enabled **and** the solver has returned a non-ambiguous bearing for that pair.

### 2.1 The five pairs

| Pair | Distance source (σ) | Direction source | **Default UI** | Post-walk UI (gated) | Refusal reason codes | Must never show |
|---|---|---|---|---|---|---|
| **iPhone ↔ iPhone** (both U1/U2) | UWB peer ranging (0.3 m) | UWB `direction` / `horizontalAngle`, **`nil` outside FOV or obstructed** [D] | `arrow` + `precisionM` when a fresh non-`nil` direction exists; otherwise `look_around` + distance + **"direction unknown"** | n/a — the walk path is Android-only (`RANGING-SOURCES` §3.4: iOS exposes no RTT) | `uwb_direction_missing`, `heading_missing`, `compass_unusable` | an arrow while `direction == nil`; a held angle past FIND-COMPASS's 5 s |
| **iPhone ↔ iPhone** (either without UWB: SE 2/3, 16e) | BLE bound (S3); GPS outdoors (S2) | GPS geometry only | list row "**Close by, no direction**" (F3); warmth trend; GPS arrow outdoors if `d > 2u` | n/a | `rssi_only`, `gps_geometry_unresolved` | any distance number < 5 m; any indoor arrow |
| **Android ↔ Android, UWB, angle-capable** | UWB (0.3 m) | `isAzimuthalAngleSupported()` azimuth/elevation [D] | `arrow` + `precisionM`; `look_around` when the capability flag is false or the sample is stale | available (better σ than NAN) — still gated off by default | `uwb_direction_missing`, `insufficient_motion`, `ambiguous_geometry` | an arrow on a phone whose capability query says no angles |
| **Android ↔ Android, UWB, distance-only** (most phones) | UWB (0.3 m) | **none from hardware** | distance label + "**direction unknown**"; warmth / Turn 360° | arrow **only** after a valid turn solve | `distance_only`, `insufficient_motion`, `ambiguous_geometry` | an arrow from the sensor — this row is the §0.1 ruling verbatim |
| **Android ↔ Android, no UWB, both API 36+ (BLE CS)** | BLE Channel Sounding (0.15 m, vendor) | none from hardware | distance label + "direction unknown" | arrow only after a valid turn solve | `distance_only`, `insufficient_motion`, `ambiguous_geometry` | a bearing derived from the distance *without* the walk gate |
| **Android ↔ Android, older (API 29+, NAN-RTT)** | Wi-Fi Aware peer RTT (2.0 m) | none from hardware | distance label + "direction unknown"; **"walk to get a direction"** prompt | arrow only after a valid turn solve — this is the row §3.4 was written for | `distance_only`, `insufficient_motion`, `ambiguous_geometry` | a straight-walk arrow; a triangle drawn from three ranges that cannot be a triangle |
| **iPhone ↔ Android** (any combination) | BLE bound indoors (S3); GPS outdoors (S2) | GPS geometry only, outdoors | "**Close by, no direction**" indoors; GPS arrow outdoors if `d > 2u` **and** both accuracies ≤ 20 m | **not available** — no iPhone RTT, no Android↔iOS NI peer session | `cross_platform`, `rssi_only`, `gps_geometry_unresolved` | any arrow indoors; any implication that UWB works across the pair |

### 2.2 Pairs that can never have a truthful arrow **offline**, today

`iPhone ↔ Android` (indoors, or out of GPS geometry) · any pair indoors without UWB (including two UWB
phones whose hardware reports no AoA, and iPhone ↔ iPhone whenever `direction` is `nil`). In every one of
these the correct product answer is a **distance bound plus a trend**, and the copy says so.

### 2.3 The walk gate, stated once — `WALK_BEARING`

The distance→bearing path (§5.3) is **specified but OFF by default**, because every number in it is a
simulation. Turning it on is a measurement decision, not a code decision:

- **Gate closed (default, Slices A–C as specified):** a distance-only pair shows distance + "direction
  unknown". No motion solver runs in the UI. This is the §0.1 ruling, unchanged.
- **Gate open (only after §5.2 reports a measured `σ_r`):** the walk prompt appears, the solver runs
  multi-start, and an **arrow is only declared when** `!ambiguous` **and** `bearingSigmaDeg ≤ 10` **and**
  legs each ≥ `walkMinLegM` **and** turn ≥ `walkMinTurnDeg` **and** compass accuracy ≤ 45°. Otherwise the
  reason code is `insufficient_motion` or `ambiguous_geometry` and the UI shows the distance.
- The gate is a single boolean in the fusion module, defaulted `false`, and its vectors pin **both** states,
  so flipping it is a one-line diff with a vector that proves which behaviour changed.

### 2.4 Device reality check — what our own hardware can do

| Device | UWB | Wi-Fi RTT / NAN | BLE CS | Consequence |
|---|---|---|---|---|
| iPhone 11+ (U1/U2) | yes | no API (§3.2 of source doc) | no | row 1 is reachable |
| iPhone SE 2/3, 16e | **no** | no | no | row 2 only |
| Galaxy S24 Ultra | yes | — (unverified) | API 36 only | row 3/4 reachable |
| Galaxy A36 | **no** | **no** — verified on device, no `wifi.rtt`, no UWB | API 36 only | **cannot demonstrate any Android distance row** |

The A36 fact is the one that hurts: our second Android phone cannot measure anything. **The Android pair
experiment is hardware-blocked** until a second UWB Android device or a wifi.rtt-capable device is available —
§5.2 states this instead of pretending the check is one device away.

---

## 3. `RANGE` (`0x08`) — how the `NIDiscoveryToken` gets there, and the decision

### 3.1 What it carries

`RANGE` is the transport for **Apple Nearby Interaction discovery tokens**, not for ranges. The ranging
numbers never touch the wire; only the credentials to *start* ranging do.

```
frame: [38 B header, type = 0x08, max_hops = 0, flags = 0x00]
       [12 B nonce || plaintext || 16 B GCM tag]
plain: kind(1) mode(1) rng_flags(1) reserved(1) seq(4) session_id(16) token_len(2) token(token_len ≤ 420)
kind:  0x01 REQ · 0x02 RSP · 0x03 STOP          mode: 0x01 apple-ni-peer
token: NIDiscoveryToken archived with NSKeyedArchiver(requiringSecureCoding: true) — opaque bytes to the
       wire, to core, and to Android
```

- **Key**: `K_rng = HKDF-SHA256(X25519(my_priv, peer_pub), salt = min||max(src,dst), info = "linkup-rng-v1"||src||dst, L=32)`,
  sealed with AES-256-GCM, `AAD` = the 38-byte header. Own label, own nonce space, own `seq` counters, so a
  `RANGE` frame can never be opened as `LOC` (vectors `loc_key_cannot_open`, `type_changed_to_loc`).
- **No signature**: the key comes from the frame's `src_id`, which is in the AAD, so paired friend A cannot
  forge a frame claiming to be friend C. Do not add Ed25519.
- **Direct only**: `max_hops = 0`, relays MUST drop and never enqueue. `ttl_sec` 1..30, default 15. Clock
  window ±30 s — deliberately narrower than LOC's ±300 s, because `RANGE` is never stored or relayed.
- **Exchange**: A sends `REQ(session_id, T_A)` every 2 s until `RSP` for that session or 15 s; B replies only
  from the foreground, ≤1 REQ/s/friend, ≤3 sessions, and can decline (consent Q1). `STOP` on Find close,
  background, **screen lock**, unpair, consent withdrawal. Tokens live in RAM for one session and are
  unarchived only after AEAD and every shape rule passed.
- **Size risk**: `token_len ≤ 420` is what keeps the frame at the 512-byte maximum. If a real archived token
  exceeds 420 bytes, the sender MUST report the exchange unavailable rather than truncate — **`R.4` step 2's
  on-device measurement is the thing that settles it, and it is unmeasured today.**

The token is opaque precisely so the carrier is transport-agnostic: BLE, the relay, or NET could carry the
same sealed blob. Only the `mode` byte and `session_id` are Apple-specific, and both are inside the ciphertext.

### 3.2 Where it stands today

`docs/SPEC.md` §5.1 (main) lists types `0x01`–`0x07` and says **"Other → drop"**, so `0x08` is dropped by
every shipped build — which is exactly the safe default before approval. The iOS transport exists but is
inert: `AppState.swift:815` constructs `RadarUWBCoordinator(exchange: nil)`, so no token is ever sent. The
reference codec and 7 vector groups (`frames`, `sender_refuses`, `initiator`, `responder`, `cross_type`,
`zero_shared`, `hkdf_labels`) live on `docs/uwb-ranging-spec-merged` `01c9833`, not on main.

### 3.3 The decision box — this is a yes/no, not a leap

> **Question for the lead:** approve `RANGE 0x08` as a normative wire type, i.e. move Appendix R into
> `docs/SPEC.md` §5/§7 with a version bump and a `SPEC_CHANGE` to `@all`?

**If YES, exactly this changes — and nothing else:**

1. `docs/SPEC.md` §5.1 gains `0x08 RANGE`; §7 gains the `RANGE` key/derivation rules. Version bump; the
   Appendix R "DRAFT" header is deleted and the normative language moves verbatim.
2. Appendix R's open questions become shipped behaviour: **Q1** per-friend "Allow precise finding" switch
   (a switch, not a REQ-time prompt) + whole-session indicator + 3-session cap + `STOP` on screen lock;
   **Q2** camera assistance stays **OFF** and is a scope entry, not a deferred decision; **Q3** no padding.
3. Persisted state gains per-friend `next_tx_seq[fp_rng]` / `last_rx_seq[fp_rng]`, stored with
   `user_id`/`ik`/`pk`, sender persists the increment **before** sending. Cold start = 0, bounded by the
   ±30 s window. A re-pair rotates `fp_rng` and resets both counters.
4. LOG-v1 may count `range_req_tx/rx`, `range_accept`, `range_decline` — **counters only**. No token, no
   `session_id`, no distance, no direction in any log, ever.
5. iOS must reproduce `core/ranging/traces/ranging_vectors.json`. Android gains one obligation: **drop
   `0x08`** (already true) and keep dropping it until it has its own mode.
6. **Approval does not ship anything.** Approving the wire unblocks Slice B; each platform still lands
   behind its own capability gate, and old builds keep dropping the type harmlessly.

**If NO, exactly this is lost — state it, do not soften it:**

1. `NIDiscoveryToken` has no authenticated carrier, so `exchange: nil` stays. **The iPhone ↔ iPhone row of
   §2.1 collapses to "BLE bound / GPS"** — i.e. it becomes the iPhone↔Android row. There is no partial
   version: an unauthenticated token exchange to a paired friend is a tracking and spoofing vector (§R.7).
2. And there is **no "send it only to friends who have it"** fallback: nothing negotiates capability, and
   §5.1 has no version form for it. Either the type is normative or the frame is never sent.
3. The app must then stop advertising precision it cannot deliver: no "Precise (UWB)" badge, no ± number
   sourced from UWB on iOS, and the Find screen for an iPhone friend is the considerate "look around" copy.
4. Cost of reversal: approving later is the same list, but every build shipped in between has a wire type
   that some other build drops — harmless, but it means the interop matrix has a gap to reason about.

### 3.4 What is explicitly not on the table

No relaying of `RANGE`. No Android↔iPhone ranging. No accessory UWB. No camera assistance in v1. No
`RANGE` frame ever carries a distance, a bearing or a position. No change to `radar6_vectors.json`, the F1
bound, the F2 rule or the warmth bands.

---

## 4. Build order — three slices, each testable without a second phone

The order is chosen so that **the honesty rules are provable before any radio exists**. Slice A cannot fail
because of hardware; Slice B cannot lie because there is no UI; Slice C cannot compute a bearing because it
is not given one.

### 4.1 Slice A — core solver + vectors (no devices, no wire, no UI)

Deliver `core/radar/finding.mjs` and `core/radar/motion_bearing.mjs`, pure functions, zero dependencies,
mirroring the house pattern (`warmth.mjs`, `compass.mjs`, `walk.mjs`): a frozen constant block, a frozen
`*_MODE`-style enum, a `reason` enum, a generator with `--check`, a `*.test.mjs`, and a vectors file.

```js
// distance -> bearing, ported from the corrected sim (39d7fbb). Multi-start; refuses.
solveMotionBearing({ samples, legM, turnDeg, headingAccuracyDeg }) ->
  { mode:'bearing'|'insufficient_motion'|'ambiguous_geometry',
    bearingDeg:number|null, bearingSigmaDeg:number|null, ambiguous:boolean,
    basins:[{bearingDeg:number, ssr:number}], reason:string }

// the ladder. Emits nothing the UI has to interpret.
declareFinding({ pair, uwb, rtt, gps, rssi, pdr, heading, now }) ->
  { mode:'arrow'|'look_around'|'no_data',     // the FIND-COMPASS three, unchanged
    source:'uwb'|'rtt_walk'|'gps'|'rssi'|'pdr'|null,
    reason:string,                             // FINDING_REASON, snake_case, frozen
    bearingDeg:number|null, distanceM:number|null, precisionM:number|null,
    directionKnown:boolean }
```

Vectors: `core/radar/traces/finding_vectors.json` + `core/radar/traces/motion_bearing_vectors.json`,
generated by `gen_finding.mjs` / `gen_motion_bearing.mjs`, **`--check` wired into CI** like the other
`gen_*.mjs`. Acceptance: `node --test core/radar/finding.test.mjs core/radar/motion_bearing.test.mjs` green,
`--check` clean, and the §6.1–§6.3 vectors present and failing when the rule is removed.

Why first: the solver and the ladder are where the honesty lives, and both are provable in `node` alone.

### 4.2 Slice B — transport wiring behind a capability gate (fake transport, no second phone)

- **iOS**: replace `exchange: nil` with the `RANGE` exchange **only after §3.3 is approved**, gated on
  `NISession.isSupported && deviceCapabilities.supportsPreciseDistanceMeasurement` and the per-friend consent
  switch. **Fix the existing gate defect**: the current check tests `supportsPreciseDistanceMeasurement` and
  never `supportsDirectionMeasurement` (`NearbyInteractionPeerRanging.swift:15`), so the app cannot tell
  "distance only" from "arrow-capable" — the direction flag must read `supportsDirectionMeasurement` and
  drive `directionKnown`.
- **Android**: `drop 0x08` (unchanged) plus the capability probe `PackageManager.hasSystemFeature("android.hardware.uwb")`
  and the `RangingCapabilities` angle query. **No model allowlist, ever.**
- Testable without a second phone: `ranging_vectors.json`'s `initiator`/`responder`/`sender_refuses` groups
  replay against a fake transport; the gate itself is a vector (`gate_closed_no_tx`, `no_consent_no_session`,
  `fourth_session_declined`, `stop_on_lock`, `token_over_420_refused`).
- Acceptance: with the gate closed, **zero** `0x08` frames leave the device (asserted, not reasoned); with it
  open, the state machine matches the vectors; Android emits nothing new at all.

### 4.3 Slice C — UI renders only what the fusion declares

Rule: **the UI has no arithmetic.** It switches exhaustively over `FINDING_REASON` and renders the mapped
copy; `arrowDeg` comes from `findCompassState` exactly as it does today.

- The port feeds `finding`'s output into the existing `plotR6`/`findCompassState` inputs — the FIND-COMPASS
  contract is **consumed, not extended** (§6.5).
- Acceptance, all vector-driven and runnable on one device or none:
  1. exhaustive switch: a `REASON` value without a copy mapping fails a compile/lint/unit test;
  2. every `finding_vectors.json` case renders the expected mode + copy + (absence of) arrow;
  3. a **source-surface guard** test: no UI file references an RSSI field when computing an angle
     (grep-based, same shape as `tools/vector-drift-guard`), which is the structural half of REQ-B;
  4. an `arrow` is only ever rendered when `finding.mode === 'arrow'` **and** `directionKnown === true`.

### 4.4 What each slice can prove with no second phone

| Slice | Proveable today | Needs hardware |
|---|---|---|
| A | everything in §6; both solver refusals; the whole ladder | nothing |
| B | gating, consent, caps, `STOP`, token size refusal, Android silence | nothing (fake transport) |
| C | every rendered state, every refusal copy, no-arrow invariants | nothing (vectors → strings) |

The first thing that genuinely needs **two phones** is §5.1/§5.2 — the measurements, not the code.

---

## 5. Measurement plan — two field checks and one experiment

Every vendor number in §1.3 is a **prior**. Until these run, `uwbSigmaM`/`nanRttSigmaM` are citations, not
observations, and `WALK_BEARING` stays `false`.

### 5.1 Field check A — the iPhone pair (closes the 0.3 m prior)

Two UWB iPhones (U1 or later), Find screen open, indoors in a crowd-like space. Walk a tape out and record,
at **0.5 / 1 / 2 / 3 / 5 / 8 m**, 10 samples each, four configurations (both screens on, one screen off, one
body between, phone in pocket):

| Record | Why it decides something |
|---|---|
| NI `distance` vs tape | replaces `uwbSigmaM` with a measured number (§1.3) |
| `direction != nil` rate, and `horizontalAngle` vs the geometric bearing | *the* number for row 1: how often an iPhone pair can honestly show an arrow at all |
| `supportsDirectionMeasurement` / `supportsPreciseDistanceMeasurement` per device | proves the §4.2 gate defect matters or not |
| archived token size, **in bytes**, max over 20 sessions | settles the `≤ 420` cap in `R.4`; if it binds, §3.1 changes |
| REQ→RSP latency, retries per session | validates the 2 s / 15 s timings |
| dropouts per minute; behaviour on background and on lock | validates `STOP` and the foreground-only envelope |
| does a **stale** direction persist after obstruction, or go `nil`? | decides whether "direction unknown" fires promptly or the arrow lies for a second |

### 5.2 Field check B — the Android pair (closes the 2 m / 0.15 m priors, opens or closes `WALK_BEARING`)

**Hardware blocker, stated up front:** our A36 has neither UWB nor `wifi.rtt` (verified on device) and the
S24 Ultra is one phone. **This check cannot run until a second capable Android device exists.** Record it as
blocked rather than skipping it silently.

When hardware exists (S24 Ultra + second UWB device; or two API 36 devices for BLE CS; or two API 29+ devices
for NAN-RTT), at **1 / 3 / 8 m**, 20 samples each:

| Record | Why it decides something |
|---|---|
| `hasSystemFeature("android.hardware.uwb")` + `RangingCapabilities` azimuth/elevation flags | which §2.1 row this device is even in |
| distance vs tape, and the **measured `σ_r`** | the number that gates `WALK_BEARING`; replaces `nanRttSigmaM` |
| NAN-RTT availability (does `setRangingEnabled` actually deliver?) and its `σ_r` | whether the fallback exists at all |
| walk solve: L-shaped pairs of legs 3/5/8 m at 90°, plus a deliberate straight walk | must reproduce §5.3's shape — **a straight walk must refuse**, and if a production straight walk resolves confidently, the multi-start is broken |
| compass accuracy in the venue, and whether 45° is ever exceeded | whether the heading reference can even break the mirror |
| three-phone triangle: how often three ranges cannot form a triangle | the `ambiguous_geometry` rate on real hardware |

### 5.3 The solver numbers this spec adopts, and why there are two sets

The corrected multi-start solver (`39d7fbb`, **local commit, not pushed**) refuses instead of guessing.
Reproduced here on node 22, geometry peer at (2, 4) m, 0.7 m steps, 400 trials/cell, seed 12345 [R]:

| `σ_r` | walk shape | median err | p90 | resolved ≤ ±20° | refused (ambiguous) |
|---|---|---|---|---|---|
| 0.5 m | straight 5 m | — | — | 0 % | **100 %** |
| 0.5 m | straight 12 m | — | — | 0 % | **100 %** |
| 0.5 m | L 3 + 3 m | 7.0° | 16.3° | 94 % | 0 % |
| 0.5 m | **L 5 + 5 m** | **3.0°** | **7.9°** | 98 % | 0 % |
| 0.5 m | L 8 + 8 m | 1.0° | 2.3° | 100 % | 0 % |
| 1.0 m | straight 5 m | 81.0° | 131.0° | 0 % | 99 % |
| 1.0 m | straight 12 m | — | — | 0 % | **100 %** |
| 1.0 m | L 3 + 3 m | 15.5° | 106.8° | 63 % | 4 % |
| 1.0 m | L 5 + 5 m | 6.5° | 22.7° | 86 % | 1 % |
| 1.0 m | **L 8 + 8 m** | **2.0°** | **5.0°** | 100 % | 0 % |
| 2.0 m | straight 5 m | 107.3° | 146.5° | 0 % | 95 % |
| 2.0 m | straight 12 m | 14.3° | 15.4° | 100 % | **98 %** |
| 2.0 m | L 3 + 3 m | 34.9° | 154.3° | 29 % | 18 % |
| 2.0 m | L 5 + 5 m | 13.2° | 31.0° | 68 % | 12 % |
| 2.0 m | L 8 + 8 m | 4.7° | 16.0° | 95 % | 0 % |

**Read the straight-12 m row at σ_r 2 m carefully — it is the argument for REQ-A in one line.** When the
multi-start solver does resolve a straight walk it is *accurate*: 14.3° median, 100 % within ±20°. It is also
the case where being wrong is 180° wrong. The solver refuses 98 % of them anyway, because "usually right" is
not the same as "knows which side". A port that reports its confidence instead of its ambiguity would ship
exactly that 2 %.

**Two sets of numbers exist for the straight walk and they disagree. Both are correct, and the difference is
the point.** `RANGING-SOURCES` §3.4(a) reports that a one-sided solver lands in the mirror basin **26–31 %**
of trials at a 5 m walk; this table reports **95–100 % refused**. They measure different things:

- §3.4(a) measured *how often the fit goes to the mirror when the solver is started on one fixed side* —
  i.e. the failure rate of the solver that shipped in the first sim.
- This table measures *how often a multi-start solver can see two basins at all*, declaring `ambiguous` when a
  second basin's SSR is within 5 % of the winner's.

**This spec adopts the multi-start number** as normative, because only it can produce a refusal. The 26–31 %
figure is retained as evidence that a one-sided solver resolves confidently to the mirror — **a port that
reproduces 26 % rather than ~100 % has not implemented the multi-start, and that is a REQ-A failure.**

Arrow-grade, by the §1.3 gate (`< 10°` p90 and a declared `bearingSigmaDeg ≤ 10`): **L 5+5 at σ_r 0.5 m**,
**L 8+8 at σ_r 1 m**, L 8+8 at σ_r 2 m is marginal (16.0° p90, fails). Hence `walkMinLegM = 4` as the floor
and the fit's own `bearingSigmaDeg` as the gate — the table is illustrative, the fit decides.

All of these are **simulation with Gaussian range error**, not a device. The geometry is part of the result:
a sim at a different peer offset gives different percentages, so the *shape* (straight refuses, a ~90° turn
resolves) is the transferable claim and the digits are not.

### 5.4 Tier-2 — the cross-platform experiment, named with its cost

**Question:** can `NINearbyAccessoryConfiguration` on iOS complete a session with an **Android phone** as the
accessory endpoint, matching Apple's NI-AP parameters over raw OOB?

```text
Cost:      half a dev-day, one iPhone (iOS 15+) + one UWB Android phone, a quiet room.
Method:    Android side per its own ranging guide — UwbRangingParams.CONFIG_UNICAST_DS_TWR, a session-key
           blob carrying Vendor ID + static STS IV, matching channel and preamble index
           (source.android.com OOB spec v3). Then see whether iOS completes a session with a PHONE.
```

**The documentation is one-sided, and that is the finding, not a caveat.** Google documents the Android side
of this handshake; Apple documents `NINearbyAccessoryConfiguration` **for accessories**, requires the
MFi-licensed protocol specification, and documents nothing for phone-to-phone use [D]. So the experiment
tests a path only one vendor has described — which is exactly why its prior is low.

**Verdict: parked, not scheduled** (§0.1 ruling). And the gate on *acting* on a green result is not
engineering: even if it works it is asymmetric, MFi-adjacent, and one iOS point release from breaking, so a
green result unlocks **a product decision about MFi risk**, not a ticket. This spec depends on it nowhere, and
if it ever goes green it changes **only** the iPhone↔Android row, and only its *distance* — the arrow still
needs a bearing source.

---

## 6. The honesty rules — normative, each with the vector that catches its removal

These are the product. The features above are how they get delivered. Each REQ names **a vector that exists
today** (so removal is caught now) and **a vector added in Slice A** (so the new modules catch it too). A port
that satisfies the UI and violates a REQ is wrong, and it will look right — that is precisely the failure mode
these are written against.

### REQ-A — An ambiguous solve MUST refuse. It must never return a bearing it cannot separate from its mirror.

A straight walk is mirror-ambiguous geometry: the fit reaches `(2.000, 4.000)` from a `+x` start and
`(−2.000, 4.000)` from a `−x` start, **both with zero residual** [R]. No walk length fixes it; averaging does
not fix it. So `solveMotionBearing` MUST multi-start on **both** sides of the walk line and MUST return
`mode: 'ambiguous_geometry'` with `bearingDeg: null` when a second basin explains the data comparably.
It MUST NOT return the winning basin when it flagged ambiguity — a `bearingDeg` in the same object as
`ambiguous: true` is the exact bug.

- **Catches removal today:** `tools/ranging/motion_bearing_sim.test.mjs` — *"zero noise, straight walk: the fit
  is exact AND correctly reported as mirror-ambiguous"* and *"the mirror-image failure is reachable: solving
  from the wrong side is not silently accepted"*. Both pass identically on a one-sided solver's good side, so
  the geometric assertion `peer.ambiguous === true` is the load-bearing half; **delete it and the suite still
  goes green** — which is why it is called out here.
- **Catches removal in Slice A:** `motion_bearing_vectors.json` cases `straight_walk_refuses_no_bearing`,
  `straight_walk_zero_noise_is_ambiguous` (asserts `bearingDeg === null` **and** `ambiguous === true`),
  `mirror_basin_never_returned`, `l_walk_resolves`, `l_walk_below_min_leg_insufficient_motion`,
  `turn_below_60_deg_refuses`. Plus `finding_vectors.json` case `ambiguous_geometry_says_direction_unknown`.
- **Removal signature:** straight-walk error percentiles reappear in a code path that also returns a bearing;
  the refusal rate on a straight walk drops from ~100 % toward ~26 % (§5.3).

### REQ-B — An RSSI-derived arrow MUST NEVER EXIST. Not as a fallback, not as a tie-break, not "just this once".

RSSI is an **upper bound**, and a loose one: at −75 dBm the bound is 23.7 m while CAL-2's point estimate is
3.59 m — a factor of 6.6 [R]. 6 dB of shadowing multiplies a distance estimate by ×1.67, and CAL-2's own
σ = 5 dB gives ×1.53 per standard deviation. A number from that cannot support an angle, and no phone exposes
BLE AoA/AoD IQ to third parties [D]. Therefore:

- `source: 'rssi'` MAY appear only with `directionKnown: false`, `bearingDeg: null`, and a bound-based label;
- **no module may compute an angle from any RSSI input**, including warmer/colder trends and Turn 360°, which
  are *gradients produced by the user's own motion* and must be labelled as trends;
- the RSSI term MUST NOT enter the inverse-variance average (§1.2 rule 1); its only role is the one-sided F1
  test against a GPS distance.

- **Catches removal today:** `compass_vectors.json` case `r6_rssi_override_plot_is_look_around` (an
  RSSI-contradicted GPS is junk, not noise — no hold, straight to `look_around`), and `radar6_vectors.json`'s
  F3 label cases; structurally, `radarPlot` returns `{kind:'ring', source:'rssi'}` with **no** `relative`
  field — the invariant to preserve is *a ring plot has no bearing field at all*.
- **Catches removal in Slice A:** `finding_vectors.json` cases `rssi_only_never_arrow`,
  `rssi_only_reason_is_rssi_only`, `rssi_plus_gps_or_uses_gps_not_midpoint`, `rssi_bound_contradicts_gps`,
  `warmth_trend_is_not_a_direction`.
- **Structural guard (the real teeth):** a source-surface test asserting no UI or fusion file reads an
  RSSI field inside an angle computation — grep-shaped, the same trick as `tools/vector-drift-guard`. A vector
  can be edited; a guard on the call sites is harder to talk around.
- **Removal signature:** any `atan2`, `bearingDeg` or `arrowDeg` whose inputs trace back to `rssiDbm` /
  `rssiDistanceM`; a "close by" friend acquiring an angle; a midpoint between an RSSI estimate and a GPS fix.

### REQ-C — A pair without a MEASURED bearing MUST say "direction unknown". It must never degrade silently.

A distance without a bearing is a good outcome; a distance **presented as if it came with a direction** is the
defect this whole thread exists to prevent. So for every case in §2.1 whose direction column is empty,
`declareFinding` MUST return `directionKnown: false` with a non-`null` `reason`, and the rendered state MUST
carry the direction-unknown marker — the shipped strings, not a new invention:

| State | Copy (exact) | Where it lives |
|---|---|---|
| list row, close | `Close by, no direction` | `ios/LinkUp/Signal/Radar6.swift:339`, `android/.../Radar6Model.kt:385` |
| point without a bearing | `<label> · direction unknown` | `android/.../MainActivity.kt:1808` |
| Find screen, no bearing | `Look around — direction unknown, follow the warmth` | `android/.../MainActivity.kt:2054` |

- **Catches removal today:** `compass_vectors.json` `heading_missing_no_arrow`,
  `r6_bad_compass_plot_is_look_around`, `list_with_distance_look_around`, `list_without_distance_no_data`,
  and `Radar6Tests.swift:137` which pins `"Close by, no direction"` as a string. These catch a *missing* arrow;
  none of them catches an *unlabelled distance*, which is why Slice A adds the positive half.
- **Catches removal in Slice A:** `finding_vectors.json` cases `distance_only_pair_direction_unknown`,
  `cross_platform_pair_direction_unknown`, `uwb_direction_missing_says_unknown`,
  `rtt_without_walk_says_unknown`, and `every_look_around_has_reason` (a sweep asserting no case has
  `mode !== 'arrow'` with `reason == null`).
- **Removal signature:** a distance label rendered with no marker and no reason; a `directionKnown: true`
  without a `bearingDeg`; a `look_around` whose copy is just "3.2 m away".

### REQ-D (supporting) — Every declared output names its source and its reason, from frozen enums.

`source` ∈ `{uwb, rtt_walk, gps, rssi, pdr, null}` (frozen, snake_case, exhaustive in every port switch) and
`reason` ∈ `FINDING_REASON` (frozen, snake_case). A missing or invented value is a hard failure, not a
default. This is what makes "degrade silently" detectable at all: silent degradation is, mechanically, an
output with no `reason`.

- **Catches removal in Slice A:** `finding_vectors.json` invariant sweep `every_case_has_source_and_reason`
  and `source_enum_is_exhaustive`; the generator's `--check` fails on an unknown enum member, exactly as
  `gen_compass.mjs` does today.

### 6.5 The copy and mode mapping — what `reason` becomes on screen

`FIND-COMPASS`'s three modes and its return contract are **FROZEN** (27 cases + 4 sequences pin them: field
names, spelling and nullability are the contract). This spec therefore **does not add a fourth mode and does
not add a field to `findCompassState`.** The refusal reason travels on the new `finding` object and maps into
the existing three, which keeps every existing vector valid and every port's exhaustive switch intact.

| `FINDING_REASON` | → FIND-COMPASS mode | Copy |
|---|---|---|
| `ok` | `arrow` | arrow + `label` + `precisionM` |
| `uwb_direction_missing` | `look_around` | `<label> · direction unknown` |
| `distance_only` | `look_around` | `<label> · direction unknown` + "walk to get a direction" *(new copy, §6.6)* |
| `cross_platform` | `look_around` | `Close by, no direction` / `<label> · direction unknown` |
| `rssi_only` | `look_around` | `Close by, no direction` (F3) |
| `gps_geometry_unresolved` | `look_around` | `<label> · direction unknown` |
| `gps_accuracy_exceeded` | `look_around` | `<label> · direction unknown` |
| `rssi_contradicts_gps` | `look_around` | `Look around — direction unknown, follow the warmth` |
| `compass_unusable` | `look_around` | `Look around — direction unknown, follow the warmth` |
| `heading_missing` | `look_around` | `Look around — direction unknown, follow the warmth` |
| `insufficient_motion` | `look_around` | "keep walking, then turn" *(new copy, §6.6)* |
| `ambiguous_geometry` | `look_around` | "can't resolve — move apart and try again" *(new copy, §6.6)* |
| `ranging_refused` | `look_around` | `UWB not available with <name>` (Appendix R §R.5) |
| `pdr_only` | `look_around` | `Close by, no direction` |
| `no_data` cases | `no_data` | the list's own copy |

### 6.6 Copy needing design review (flagged, not invented here)

Three states have no shipped string. They are **new copy, required by Slice C, and must go through the usual
copy pass** — this spec names the intent, not the final wording: the walk prompt (`insufficient_motion`), the
can't-resolve prompt (`ambiguous_geometry`), and "walk to get a direction" on a distance-only row. Until they
exist, those reasons MUST fall back to the shipped direction-unknown strings above rather than to silence.

---

## 7. Out of scope, and what this document does not authorise

Reading this doc approves **nothing**. Specifically it does not:

- change `RANGE 0x08`, `docs/SPEC.md`, `core/ranging`, `core/radar/*`, any `.swift`/`.kt`, or any `*_vectors.json`;
- authorise enabling camera assistance, relaying, or any Android↔iOS UWB attempt;
- authorise setting `WALK_BEARING = true` (that is §5.2's result, not a decision);
- touch the F1 bound, the F2 rule, the F3 labels, `radar6_vectors.json`, `compass_vectors.json` or the
  warmth bands;
- schedule the tier-2 experiment (§5.4 — parked).

---

## 8. The three open decisions, as taken here (and what would reverse each)

Recorded so the lead has something to overrule rather than a question to answer. None is silently load-bearing.

**D1 — Does the walk path give an arrow to a *UWB distance-only* Android pair?**
Two rulings collide there: §0.1 says an Android pair without AoA "ships the DISTANCE, never the arrow", while
§3.4 rules distance→bearing in as "allowed for R&D as a measured bearing". **Taken here:** both are satisfied
by splitting capability from enablement — the walk path is *specified* for every metre-class distance-only
row (§2.1) but **gated off by default** (`WALK_BEARING = false`), so the shipped behaviour is exactly §0.1's
ruling and the arrow only appears after §5.2 measures `σ_r`. Reversal: if the lead reads §0.1 as banning the
walk path outright, delete the post-walk column and the gate — nothing else in the spec moves.

**D2 — Extend the frozen FIND-COMPASS enum with `insufficient_motion` / `ambiguous_geometry`, or keep it intact?**
§3.4 of the source doc calls for them "as first-class outcomes next to `look_around`", but `findCompassState`'s
return contract is RULED, closed and frozen, and pinned by 31 vectors. **Taken here:** keep the contract
untouched; carry the reasons on a **new orthogonal axis** in a new module (`finding.mjs` → `plot`), following
the existing precedent where `WALK_REASON` and `WALK_FALLBACK` are deliberately separate axes because
"conflating them produced two different reasons for the same missing-sensor situation". Reversal: if the lead
wants the reasons inside the compass contract, it is a version bump of a frozen contract plus 31 replayed
vectors — say so before Slice C.

**D3 — Which harness's straight-walk numbers are normative?**
The corrected multi-start sim refuses 95–100 % of straight walks; `RANGING-SOURCES` §3.4(a) reports the mirror
basin chosen in 26–31 % of trials. They measure different things (§5.3). **Taken here:** the multi-start
refusal rate is normative because only it can produce a refusal, and 26–31 % is retained as the *diagnostic*
for "the solver is still one-sided". Reversal: only if a real-device walk (§5.2) shows a multi-start straight
walk resolving confidently, which would mean the basin test's 5 % SSR tolerance is too loose.

Two more that are the **lead's**, not mine, and are stated as closed yes/no questions rather than decisions:
`RANGE 0x08` approval (§3.3) and responder consent Q1 (a switch, not a prompt).

---

## 9. Inputs, provenance, and what is not measured

| Input | Commit | Used for |
|---|---|---|
| `docs/research/RANGING-SOURCES.md` | `ea8b27f` (branch `docs/ranging-sources-rulings`) | the capability matrix, the RTT split, §3.4 distance→bearing, §5.3 fusion rules, the §0.1 rulings |
| `docs/spec/FIND-COMPASS.md` + `core/radar/compass.mjs` | `origin/main` `42a3c3a` | the arrow contract, F2 gate, modes, hysteresis, REQ-1..4, the frozen enum |
| `docs/SPEC.md` Appendix R + `core/ranging/*` | `01c9833` (branch `docs/uwb-ranging-spec-merged`) | the `RANGE 0x08` frame, keys, state machine, open questions Q1–Q3 |
| `core/radar/radar.mjs` (`RADAR6`, `plotR6`, `radarPlot`, F1/F2/F3), `walk.mjs`, `warmth.mjs` | `origin/main` `42a3c3a` | every [INHERITED] constant, the r6 plot fields, the reason-enum precedent |
| `tools/ranging/motion_bearing_sim.mjs` — **both versions** | `e9200d5` (pushed) and `39d7fbb` (local, **unpushed**) | §5.3; the one-sided vs multi-start contrast that D3 and REQ-A rest on |
| `docs/research/uwb-repos-ios.md` (task `d3f9f87c`), `docs/research/uwb-repos-android.md` (task `f1b68604`) | pending sibling agents | **not yet folded in** — see §9.1 |

Claim markers carry over from the source doc: **[R]** reproduced on this host, **[D]** vendor documentation,
**[T3]** third-party, **[U]** unverified, **[INHERITED]** already in the codebase.

**What is not measured, and must not be claimed:** no UWB, no Wi-Fi RTT, no BLE CS and no GPS observation
exists behind any number in this document. There is no iPhone, no UWB Android phone, no Xcode and no Android
SDK here. The vendor figures are citations; the solver tables are simulation with Gaussian range error; the
`σ` values in §1.3 are priors that §5 exists to replace.

### 9.1 Sibling research — merge note

The two repo-mining docs were still in flight when this was written. When they land, fold in **only** these
four things, and keep them additive (they change no REQ):

1. **The `NIDiscoveryToken` archive pattern** (`NSKeyedArchiver` vs `Codable`) — if a reference repo shows the
   archived token's real size, it may pre-empt §5.1's byte-count measurement and constrain `token_len ≤ 420`.
2. **Session lifecycle handling** — suspension on background, `invalidate()` ordering, peer-lost. Feeds §3.1's
   `STOP` rules if any repo shows a case Appendix R misses.
3. **The cross-platform verdict** from `dustedrob/multi-platform-uwb` — either *confirms* §2.1's iPhone↔Android
   row or is the first evidence that would reopen §5.4. Both outcomes are actionable; neither changes a REQ.
4. **`androidx.core.uwb` vs `android.ranging`** and the multilateration solver in
   `projectuniverse/uwb-indoor-positioning` — the latter is a second opinion on REQ-A's mirror handling, and if
   it is *silent* about the reflection, that is a finding worth one line in §5.3.

Anything in those docs that contradicts §2.1 or §6 is a review finding against **this** document, not a
reason to soften a REQ.

---

## 10. Review asks, in priority order

1. **§3.3 — `RANGE 0x08`: yes or no.** It is a yes/no with the two consequence lists written out; nothing else
   in the build order is blocked by it except Slice B's sender.
2. **§2.1 rows 3–6 — confirm the walk path stays `WALK_BEARING = false`** until §5.2 exists (D1).
3. **§6 — confirm the three REQs and their vectors are the acceptance bar for a port**, and that a port
   passing the UI while violating REQ-A/B/C is rejected.
4. **§5.2 — the hardware blocker.** The Android pair cannot be measured with an S24 Ultra and an A36. Someone
   has to decide whether a second UWB/RTT Android device is bought, borrowed, or the row stays a prior.
