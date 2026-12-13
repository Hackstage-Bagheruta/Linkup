# LOC-RSSI-EST — Finder-Side RSSI Location Estimate (Method C)

Task: `59fd3132` · Reference: `core/radar/rssi_est.mjs` · Vectors: `core/radar/traces/rssi_est_vectors.json` · Generator: `core/radar/gen_rssi_est.mjs`

## 1. Purpose & Privacy Boundary

`LOC-RSSI-EST` is **Method C (`rssi`)** of LinkUp's redundant 3-method friend localization system (`docs/spec/LOC-FUSE.md`):

- **Method A (`ble`):** Friend's own GPS sent E2E-encrypted over BLE (`RADAR-3` `LOC` `0x04`).
- **Method B (`net`):** Friend's own GPS via blind internet mailbox (`RADAR-3 §NET`).
- **Method C (`rssi`):** Purely **finder-side** estimate computed locally on the finder's phone from BLE RSSI observations + the finder's own sensors (GPS track or compass heading).

**Privacy invariant:** Zero data is sent to third parties or other festival phones. Crowd triangulation from random bystanders is explicitly out of scope (infeasible due to uncalibrated TX powers, rotating MACs, and privacy).

## 2. Method C1 — Walk-Aperture Position (`estimateFromWalk`)

### Model & Inputs
- `samples`: `Array<{ t, rssi }>` (finder's raw or Kalman-filtered BLE RSSI samples in `[-127, 20]` dBm; also accepts `at`/`tSec` and `rssiDbm`).
- `ownTrack`: `Array<{ t, lat, lon, accM? }>` (finder's own GPS track).
- Path-loss model:
  $$\widehat{\text{RSSI}}(d) = P_0 - 10\,n \log_{10}(\max(1, d))$$
  with defaults `txPowerDbm = -59` dBm, `pathLossN = 2.4`, `earthRadiusM = 6_371_000` (matching `RADAR-3`/`RADAR-6`).

### Algorithm (Deterministic 2D Huber Bayesian Grid)
1. **Validation & pairing:** Filter valid samples and track points; linearly interpolate `ownTrack` at each sample timestamp within `maxSampleTrackGapSec = 5 s`; retain samples within `maxWalkWindowSec = 60 s` of the newest paired sample.
2. **Sufficiency gates (return `null` if unmet):**
   - `samplesUsed >= minWalkSamples` (`6`).
   - Track aperture (max pairwise finder separation) `>= minTrackApertureM` (`8 m`). A stationary finder cannot disambiguate direction from scalar RSSI.
3. **2D grid posterior:** Project finder positions to local East-North meters `(x, y)`. Evaluate a coarse `2.0 m` grid centered on the strongest-RSSI anchor, using Huber-robust log-likelihood (`rssiSigmaDb = 4.5 dB`, `huberK = 1.8`) so transient `-10..-15 dB` body-shadow dips do not pull the estimate off-target. Refine on a `0.5 m` grid (`±4 m`) around the coarse MAP cell.
4. **Honest uncertainty (`accM`):** Combine global coarse posterior RMS radius (`× 1.25`) in quadrature with the median finder GPS accuracy (`defaultOwnAccM = 4 m`). If raw uncertainty exceeds `maxAmbiguousAccM = 32 m` (e.g., severe straight-line mirror ambiguity), return `null`; otherwise clamp `accM` to `[5, 25]` m (realistically 5–15 m for L-turn / arc walks).
5. **Output:** `{ lat, lon, accM, samplesUsed, apertureM } | null`.

### Integration with `LOC-FUSE`
`toFuseSource(estimate, atSec)` converts a walk-aperture result into a `LOC-FUSE` Method C entry:
```js
{ source: 'rssi', lat, lon, accM, at: atSec }
```
`LOC-FUSE` applies a `10 s` TTL to `rssi` sources and weights them by $1/\text{accM}^2$, so a noisy RSSI estimate never distorts accurate BLE/NET fixes, while still voting down an outlier or serving as the sole fallback when both BLE and NET fixes are unavailable.

## 3. Method C2 — Body-Turn Bearing (`estimateBearingFromTurn`)

**Input is RAW advert RSSI** (RADAR-PRECISION F4, `5151407c`): each sample pairs one advert's raw RSSI with
the heading at that advert's timestamp. CAL-2's p75 window + Kalman (time constant ~1.8 s at 10 Hz) lags a
30°/s turn by ~60° in the turn direction (vectors `turn_lag_*`: raw cw/ccw error ≤ 15°, filtered ≥ 30°).

### Model & Inputs
- `samples`: `Array<{ headingDeg, rssi }>` recorded while the finder holds the phone against their chest and rotates ~360°.
- Human body attenuation at 2.4 GHz (`10–20 dB`) creates a cardioid pattern whose peak aligns with the friend's direction:
  $$\text{RSSI}(\theta) \approx a_0 + c\cos\theta + s\sin\theta$$

### Algorithm
1. **Sector binning:** Partition `[0°, 360°)` into `12` sectors of `30°` and take the per-sector median RSSI (eliminates uneven rotation-speed bias and single-sample spikes).
2. **Sufficiency gates (return `null` if unmet):**
   - `samplesUsed >= minTurnSamples` (`8`).
   - Angular coverage `>= minTurnCoverageDeg` (`240°`, at least 8 of 12 sectors).
   - Peak-to-trough sector contrast `>= minTurnContrastDb` (`4 dB`).
3. **Closed-form cardioid fit:** Solve the 3×3 normal equations for `(a0, c, s)`. Peak bearing is `normalizeDegrees(atan2(s, c))`. Map cardioid amplitude-to-residual SNR monotonically into `spreadDeg ∈ [30°, 60°]`.
4. **Output:** `{ bearingDeg, spreadDeg, samplesUsed, coverageDeg, contrastDb } | null`. Emits a **bearing cone only** (never `lat`/`lon`, never fed as a position into `LOC-FUSE`).

## 4. Verification & Calibration

Run:
```bash
node core/radar/gen_rssi_est.mjs --check
node --test core/radar/*.test.mjs
```

Golden vectors (`core/radar/traces/rssi_est_vectors.json`) include 12 synthetic walk-aperture traces (path-loss + Gaussian multipath + 10–25% body-shadow dips) + 3 negative controls, and 8 synthetic body-turn traces (10–20 dB body shadow across all quadrants) + 3 negative controls. Acceptance requires `>= 80%` of known-position cases within stated `accM` (current: **10/12 = 83.3%**) and `>= 80%` of known-bearing turn cases within `spreadDeg` (current: **8/8 = 100%**).

## 5. Ports

| Port | Code | Vectors | Notes |
|---|---|---|---|
| iOS (`665ea52f`) | `ios/LinkUp/Signal/RssiEst.swift` | `ios/LinkUpTests/RssiEstVectorTests.swift` | `estimateFromWalk` feeds LOC-FUSE source C (`toFuseSource`) for the friend open in Find; `estimateBearingFromTurn` powers Find's "Turn 360° to find the direction" cone |

iOS replays every `walk` and `turn` case. `lat`/`lon` and `contrastDb` are compared at `1e-6`; `accM`,
`apertureM`, `bearingDeg` and `spreadDeg` at the vectors' `float_tolerance` (`1e-4`), because
`gen_rssi_est.mjs` stores those four rounded to 4 decimal places (up to `5e-5` of rounding in the golden
value itself, so `1e-6` is not reachable for them).
