# LinkUp Signal Math Module (`core/signal/`)

Pure, phone-free, zero-dependency, deterministic signal processing and passive crowd estimation module for LinkUp (Android & iOS).

**Scope & Non-Goals**
- **Included:** 1D scalar Kalman filter on BLE RSSI -> distance estimate, compass bearing-window gating (with wrap-around & hysteresis), HyperLogLog (64-bit) passive crowd estimator for BLE device addresses with per-stage aggregation.
- **Explicitly excluded (v1):** BLE transport/scanning, cryptography, and any on-device ML.

---

## Running Tests

Requires Node.js >= 20 (zero `npm install`, uses built-in `node:test`):

```bash
node --test core/signal/signal.test.mjs
node core/signal/gen_parity.mjs --check
```

---

## Deterministic Interface Spec (Android / Kotlin & iOS / Swift)

All numeric computations use IEEE-754 double precision (`Double` in Kotlin/Swift, `number` in JS) and unsigned 64-bit integer arithmetic (`ULong` in Kotlin, `UInt64` in Swift, `BigInt` masked to `0xFFFFFFFFFFFFFFFF` in JS).

### 1. RSSI 1D Kalman Filter & Distance Estimator (`kalman.mjs`)

#### Configuration (`KalmanConfig`)
| Field | Type | Default | Unit / Meaning |
| --- | --- | --- | --- |
| `processNoiseQ` | `Double` | `0.125` | dBm² per step (or per second when `dtSec != null`) |
| `measurementNoiseR` | `Double` | `4.0` | dBm² (typical BLE RSSI variance, $\sigma \approx 2\,\text{dBm}$) |
| `txPowerDbm` | `Double` | `-59.0` | Calibrated RSSI at 1.0 m (dBm) |
| `pathLossExponent` | `Double` | `2.2` | Path-loss exponent $n$ (outdoor/festival crowd) |
| `minDistanceM` | `Double` | `0.1` | Lower clamp on distance output (meters) |
| `maxDistanceM` | `Double` | `100.0` | Upper clamp on distance output (meters) |
| `minValidRssiDbm` | `Double` | `-127.0` | Minimum valid BLE RSSI (dBm) |
| `maxValidRssiDbm` | `Double` | `20.0` | Maximum valid BLE RSSI (dBm) |

#### Algorithm (`RssiKalmanFilter.update(rssiDbm, dtSec = null)`)
1. Validate `rssiDbm` is finite and within `[minValidRssiDbm, maxValidRssiDbm]`; validate `dtSec` is `null` or finite `> 0`.
2. **First sample:**
   - $x_0 = z_0$, $P_0 = R$, $K_0 = 1.0$.
3. **Subsequent sample $z_k$:**
   - $Q_{\text{eff}} = \text{dtSec} \neq \text{null} \;?\; Q \cdot \text{dtSec} : Q$
   - $P_{\text{pred}} = P_{k-1} + Q_{\text{eff}}$
   - $K_k = \dfrac{P_{\text{pred}}}{P_{\text{pred}} + R}$
   - $x_k = x_{k-1} + K_k (z_k - x_{k-1})$
   - $P_k = (1 - K_k) \cdot P_{\text{pred}}$
4. **Log-distance path-loss model:**
   $$d = \operatorname{clamp}\!\left(10^{\frac{\text{txPowerDbm} - x_k}{10 \cdot n}},\; \text{minDistanceM},\; \text{maxDistanceM}\right)$$
5. **Proximity buckets (`distanceToProximityBucket`):**
   - `IMMEDIATE`: $d \le 2.0\,\text{m}$
   - `NEAR`: $2.0 < d \le 10.0\,\text{m}$
   - `FAR`: $10.0 < d \le 30.0\,\text{m}$
   - `OUT_OF_RANGE`: $d > 30.0\,\text{m}$

#### Output (`KalmanOutput`)
```json
{
  "filteredRssiDbm": -65.42,
  "distanceM": 1.96,
  "proximity": "IMMEDIATE",
  "covariance": 0.48,
  "kalmanGain": 0.12,
  "sampleCount": 12
}
```

---

### 2. Compass Gating / Bearing Window (`compass.mjs`)

All angles are in degrees, clockwise from North (`0° = N`, `90° = E`, `180° = S`, `270° = W`).

#### Functions
- `normalizeAngleDeg(deg) -> Double` in $[0, 360)$.
- `shortestSignedAngleDiffDeg(fromDeg, toDeg) -> Double` in $(-180, 180]$ (`+` clockwise / right, `-` counter-clockwise / left).
- `angularDistanceDeg(aDeg, bDeg) -> Double` in $[0, 180]$.
- `isWithinBearingWindow(headingDeg, targetBearingDeg, halfWindowDeg = 22.5)`:
  - `inGate`: `absErrorDeg <= halfWindowDeg`
  - `signedErrorDeg`: `shortestSignedAngleDiffDeg(headingDeg, targetBearingDeg)`
  - `absErrorDeg`: `abs(signedErrorDeg)`
  - `normalizedOffset`: `signedErrorDeg / halfWindowDeg` (`0.0` = dead center, `±1.0` = gate edge)
- `circularEmaStepDeg(prevHeadingDeg, newHeadingDeg, alpha)`:
  - Unit-vector EMA: $\bar{s} = (1-\alpha)\sin\theta_{\text{prev}} + \alpha\sin\theta_{\text{new}}$, $\bar{c} = (1-\alpha)\cos\theta_{\text{prev}} + \alpha\cos\theta_{\text{new}}$, $\theta = \operatorname{normalize}(\operatorname{atan2}(\bar{s}, \bar{c}))$.

#### Stateful Gate (`CompassGate`)
| Config Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `halfWindowDeg` | `Double` | `22.5` | Half-width of forward radar cone (`45°` total) |
| `hysteresisDeg` | `Double` | `3.0` | Exit margin to prevent flicker at boundary |
| `smoothingAlpha` | `Double?` | `null` | Optional circular EMA weight in `(0, 1]` |

- **Transition rules:**
  - `false -> true` when `absErrorDeg <= halfWindowDeg`.
  - `true -> false` when `absErrorDeg > halfWindowDeg + hysteresisDeg`.

#### Output (`CompassGateOutput`)
```json
{
  "inGate": true,
  "headingDeg": 358.0,
  "signedErrorDeg": 4.0,
  "absErrorDeg": 4.0,
  "normalizedOffset": 0.17777777777777778
}
```

---

### 3. HyperLogLog Passive Crowd Estimator & Per-Stage Aggregation (`hll.mjs`)

Passively counts unique BLE advertiser addresses (including phones/wearables **without** LinkUp installed) with fixed, bounded memory and lossless union merging across scans/devices.

#### Parameters & Memory Footprint
| Precision `p` | Registers `m = 2^p` | Register RAM | Serialized Size | Theoretical Std Error ($1.04/\sqrt{m}$) |
| --- | --- | --- | --- | --- |
| `10` | `1024` | `1,024 B` (1 KB) | `1,025 B` | `3.25%` |
| **`11` (default)** | **`2048`** | **`2,048 B` (2 KB)** | **`2,049 B`** | **`2.30%`** |
| `12` | `4096` | `4,096 B` (4 KB) | `4,097 B` | `1.625%` |

- Default `p = 11`: **2,048 bytes (2 KB)** per stage sketch, **2,049 bytes** serialized (`[precision: u8, registers: u8[2048]]`), delivering `< 5%` error on 10,000+ synthetic device IDs with wide safety margin.

#### Deterministic Address Normalization & 64-bit Non-Crypto Hash
1. **Normalize string address:** trim whitespace, remove `:` and `-`, uppercase ASCII, encode bytes (`"aa:bb:cc:dd:ee:ff"` == `"AA-BB-CC-DD-EE-FF"` == `"AABBCCDDEEFF"`). Raw `Uint8Array` bytes are hashed directly.
2. **FNV-1a 64-bit:**
   - `h = 0xcbf29ce484222325`
   - For each byte `b`: `h = ((h ^ b) * 0x100000001b3) & 0xffffffffffffffff`
3. **SplitMix64 finalizer** (ensures uniform avalanche even for sequential BLE MACs):
   - `h ^= (h >>> 30)`
   - `h = (h * 0xbf58476d1ce4e5b9) & 0xffffffffffffffff`
   - `h ^= (h >>> 27)`
   - `h = (h * 0x94d049bb133111eb) & 0xffffffffffffffff`
   - `h ^= (h >>> 31)`
   - **Golden vector:** `hash64(normalizeBleAddress("AA:BB:CC:DD:EE:FF")) == 0xaf8dd0b76162d85f`
4. **Register update:**
   - `idx = h >>> (64 - p)` (top `p` bits, in `[0, m - 1]`)
   - `w = h & ((1 << (64 - p)) - 1)` (remaining `64 - p` bits)
   - `rho = clz(w, width = 64 - p) + 1` (1-based index of first `1` bit, in `[1, 65 - p]`)
   - `registers[idx] = max(registers[idx], rho)`
5. **Estimate:**
   - $\alpha_m = \frac{0.7213}{1 + 1.079 / m}$ for $m \ge 128$ ($\alpha_{16}=0.673, \alpha_{32}=0.697, \alpha_{64}=0.709$).
   - $E = \dfrac{\alpha_m \cdot m^2}{\sum_{j=0}^{m-1} 2^{-\text{registers}[j]}}$
   - Small-range LinearCounting correction: if $E \le 2.5 m$ and $V > 0$ (count of zero registers), return $m \ln(m / V)$; else return $E$.
6. **Merge:** `dest.registers[i] = max(dest.registers[i], src.registers[i])` for all `i in [0, m)`.

#### Per-Stage Aggregation (`StageCrowdAggregator`)
- `observe(stageId, deviceAddr)` — adds BLE address to `stageId`'s HLL sketch.
- `mergeStageSketch(stageId, sketch)` — merges another device's HLL sketch into `stageId`.
- `estimateStage(stageId) -> { stageId, estimatedCount, crowdLevel, memoryBytes }`.
- `estimateAllStages() -> Array<StageEstimate>` (sorted by `stageId`).
- `estimateTotalUnique() -> { estimatedCount, crowdLevel, stageCount, totalMemoryBytes }` (merges all stage sketches so attendees visiting multiple stages are deduplicated).
- **Default `crowdLevel` thresholds:** `LOW` (`< 50`), `MODERATE` (`50..249`), `HIGH` (`250..999`), `PACKED` (`>= 1000`).

---

## Golden Parity Vectors (`core/signal/traces/parity_vectors.json`)

For exact cross-language parity verification in Kotlin (`android/`) and Swift (`ios/`), `core/signal/traces/parity_vectors.json` is generated deterministically from the frozen defaults (`Q=0.125`, `R=4.0`, `txPowerDbm=-59.0`, `n=2.2`, `halfWindowDeg=22.5`, `hysteresisDeg=3.0`, `p=11`) by `core/signal/gen_parity.mjs`.

- **Regenerate:** `node core/signal/gen_parity.mjs`
- **Verify semantically:** `node core/signal/gen_parity.mjs --check` (also asserted by `node --test core/signal/signal.test.mjs` — exact match on integers/strings/hex/structure, relative & absolute `1e-12` tolerance on doubles to accommodate cross-platform libm 1-ULP differences)

### JSON Schema (`schema_version: 1`)
- `frozen_defaults`: exact Kalman, Compass, and HLL parameters used to generate the file.
- `kalman_traces`: array matching `core/signal/traces/rssi_traces.json` in order. Each trace contains `name` and `samples[]` with `{ index, raw_rssi_dbm, filtered_rssi_dbm, distance_m, proximity }` (`filtered_rssi_dbm` and `distance_m` formatted to 15 significant digits).
- `hash64_vectors`: 20 normalized BLE addresses (including `"AA:BB:CC:DD:EE:FF"` -> `0xaf8dd0b76162d85f`, plus lowercase, dash-delimited, and whitespace-padded variants), each with `{ input, canonical, hash64_hex, hash64_dec }`.
- `hll_vectors`: `precision: 11`, fixed ID format `"02:00:00:%02x:%02x:%02x"` for `i in [0, count - 1]` (`b3=(i>>16)&0xff`, `b4=(i>>8)&0xff`, `b5=i&0xff`), and `checkpoints[]` for `count ∈ {100, 1000, 10000}` with `{ count, id_range, estimate, rounded_estimate, relative_error_pct, nonzero_registers, registers_hash64_hex }`.
- `compass_gate_vectors`: `target_bearing_deg: 355.0`, `half_window_deg: 22.5`, `hysteresis_deg: 3.0`, and `steps[]` covering North `359° <-> 0°` wrap-around and hysteresis entry/hold/exit transitions with `{ index, heading_deg, in_gate, signed_error_deg, abs_error_deg, normalized_offset }`.
