import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RSSI_EST,
  expectedRssiDbm,
  estimateFromWalk,
  estimateBearingFromTurn,
  toFuseSource,
  haversineMeters,
  normalizeDegrees,
} from './rssi_est.mjs';
import { fuseLocations } from './fuse.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'rssi_est_vectors.json'), 'utf8'));
const TOL = V.float_tolerance;

function near(actual, expected, tol, msg) {
  assert.ok(Number.isFinite(actual), `${msg}: actual ${actual} not finite`);
  assert.ok(Math.abs(actual - expected) <= tol, `${msg}: ${actual} != ${expected} (tol ${tol})`);
}

function angleDiffDeg(a, b) {
  const d = Math.abs(normalizeDegrees(a) - normalizeDegrees(b));
  return d > 180 ? 360 - d : d;
}

test('RSSI_EST constants match the golden vector contract', () => {
  for (const [k, v] of Object.entries(V.constants)) {
    assert.deepEqual(RSSI_EST[k], v, `constant ${k}`);
  }
});

test('walk-aperture vectors replay deterministically and hit >= 80% calibration within stated accM', () => {
  let knownTotal = 0;
  let withinAcc = 0;
  for (const c of V.walk) {
    const got = estimateFromWalk(c.samples, c.ownTrack);
    if (c.expected == null) {
      assert.equal(got, null, `${c.id}: expected null`);
      continue;
    }
    assert.ok(got, `${c.id}: expected a walk estimate`);
    near(got.lat, c.expected.lat, TOL, `${c.id} lat`);
    near(got.lon, c.expected.lon, TOL, `${c.id} lon`);
    near(got.accM, c.expected.accM, TOL, `${c.id} accM`);
    assert.equal(got.samplesUsed, c.expected.samplesUsed, `${c.id} samplesUsed`);
    near(got.apertureM, c.expected.apertureM, TOL, `${c.id} apertureM`);

    assert.ok(got.accM >= RSSI_EST.minAccM && got.accM <= RSSI_EST.maxAccM, `${c.id}: accM ${got.accM} out of realistic bounds`);

    const errM = haversineMeters(got.lat, got.lon, c.trueFriend.lat, c.trueFriend.lon);
    knownTotal += 1;
    if (errM <= got.accM) withinAcc += 1;
  }
  assert.ok(knownTotal >= 10, `expected >= 10 known-position walk cases, got ${knownTotal}`);
  const hitRate = withinAcc / knownTotal;
  assert.ok(
    hitRate >= 0.8,
    `walk-aperture calibration ${withinAcc}/${knownTotal} (${(hitRate * 100).toFixed(1)}%) below 80% acceptance`,
  );
});

test('body-turn vectors replay deterministically and hit >= 80% within stated spreadDeg', () => {
  let knownTotal = 0;
  let withinSpread = 0;
  for (const c of V.turn) {
    const got = estimateBearingFromTurn(c.samples);
    if (c.expected == null) {
      assert.equal(got, null, `${c.id}: expected null`);
      continue;
    }
    assert.ok(got, `${c.id}: expected a turn bearing estimate`);
    near(got.bearingDeg, c.expected.bearingDeg, TOL, `${c.id} bearingDeg`);
    near(got.spreadDeg, c.expected.spreadDeg, TOL, `${c.id} spreadDeg`);
    assert.equal(got.samplesUsed, c.expected.samplesUsed, `${c.id} samplesUsed`);
    assert.equal(got.coverageDeg, c.expected.coverageDeg, `${c.id} coverageDeg`);
    near(got.contrastDb, c.expected.contrastDb, TOL, `${c.id} contrastDb`);

    assert.ok(
      got.spreadDeg >= RSSI_EST.minSpreadDeg && got.spreadDeg <= RSSI_EST.maxSpreadDeg,
      `${c.id}: spreadDeg ${got.spreadDeg} out of [30, 60]`,
    );
    // Body-turn returns a bearing cone, never lat/lon.
    assert.equal('lat' in got, false, `${c.id}: body-turn must not emit lat`);
    assert.equal('lon' in got, false, `${c.id}: body-turn must not emit lon`);

    const errDeg = angleDiffDeg(got.bearingDeg, c.trueBearingDeg);
    knownTotal += 1;
    if (errDeg <= got.spreadDeg) withinSpread += 1;
  }
  assert.ok(knownTotal >= 8, `expected >= 8 known-bearing turn cases, got ${knownTotal}`);
  const hitRate = withinSpread / knownTotal;
  assert.ok(
    hitRate >= 0.8,
    `body-turn calibration ${withinSpread}/${knownTotal} (${(hitRate * 100).toFixed(1)}%) below 80% acceptance`,
  );
});

test('estimateFromWalk rejects invalid, empty, or insufficient inputs cleanly', () => {
  assert.equal(estimateFromWalk(null, []), null);
  assert.equal(estimateFromWalk([], null), null);
  assert.equal(estimateFromWalk([], []), null);
  // Out-of-range RSSI & NaN coordinates are dropped -> insufficient samples.
  const badSamples = Array.from({ length: 10 }, (_, i) => ({ t: i, rssi: i % 2 === 0 ? NaN : 50 }));
  const track = [
    { t: 0, lat: 43.9245, lon: 28.6365 },
    { t: 10, lat: 43.9247, lon: 28.6367 },
  ];
  assert.equal(estimateFromWalk(badSamples, track), null);
});

test('estimateBearingFromTurn rejects invalid, empty, or insufficient inputs cleanly', () => {
  assert.equal(estimateBearingFromTurn(null), null);
  assert.equal(estimateBearingFromTurn([]), null);
  assert.equal(estimateBearingFromTurn([{ headingDeg: NaN, rssi: -60 }]), null);
});

test('toFuseSource formats a walk estimate as LOC-FUSE source C ("rssi") and fuses cleanly', () => {
  const c = V.walk.find((x) => x.expected != null);
  const est = estimateFromWalk(c.samples, c.ownTrack);
  const now = 1_797_100_050;
  const src = toFuseSource(est, now);
  assert.equal(src.source, 'rssi');
  assert.equal(src.lat, est.lat);
  assert.equal(src.lon, est.lon);
  assert.equal(src.accM, est.accM);
  assert.equal(src.at, now);
  assert.equal(toFuseSource(null, now), null);

  // Feeds directly into LOC-FUSE as Method C (sole fallback or alongside BLE/NET).
  const fusedAlone = fuseLocations([src], now);
  assert.ok(fusedAlone);
  assert.deepEqual(fusedAlone.used, ['rssi']);
  assert.deepEqual(fusedAlone.rejected, []);

  const bleAgree = { source: 'ble', lat: c.trueFriend.lat, lon: c.trueFriend.lon, accM: 5, at: now - 2 };
  const netOutlier = { source: 'net', lat: c.trueFriend.lat + 0.002, lon: c.trueFriend.lon + 0.002, accM: 6, at: now - 5 };
  const fused = fuseLocations([bleAgree, netOutlier, src], now);
  assert.ok(fused);
  assert.ok(fused.used.includes('rssi'));
  assert.ok(fused.used.includes('ble'));
  assert.deepEqual(fused.rejected, ['net']);
});

test('expectedRssiDbm clamps distance below 1 m to txPowerDbm', () => {
  assert.equal(expectedRssiDbm(0.1), RSSI_EST.txPowerDbm);
  assert.equal(expectedRssiDbm(1.0), RSSI_EST.txPowerDbm);
  assert.ok(expectedRssiDbm(10.0) < RSSI_EST.txPowerDbm);
});

test('RADAR-PRECISION F4: turn 360 with raw RSSI is unbiased, CAL-2-filtered RSSI lags ~60 deg', () => {
  assert.equal(V.turn_lag.length, 4);
  for (const c of V.turn_lag) {
    const est = estimateBearingFromTurn(c.samples);
    assert.ok(est, c.id);
    assert.ok(Math.abs(est.bearingDeg - c.expected.bearingDeg) < 1e-4, c.id);
    if (c.input === 'raw') assert.ok(c.expected.errorDeg <= 15, `${c.id}: raw error ${c.expected.errorDeg}`);
    else assert.ok(c.expected.errorDeg >= 30, `${c.id}: filtered must show the lag bias (regression proof)`);
  }
});

test('RADAR-PRECISION F4: the turn-360 bias follows the direction of rotation (+cw, -ccw)', () => {
  // turn_lag pins the magnitude with an unsigned errorDeg, so a port that MIRRORS the bias would pass
  // there; these cases pin the sign on the same 10 Hz / 12 s traces.
  assert.equal(V.turn360_bias.length, 4);
  const byId = Object.fromEntries(V.turn360_bias.map((c) => [c.id, c]));
  for (const dir of ['cw', 'ccw']) {
    const sign = dir === 'cw' ? 1 : -1;
    const raw = byId[`turn360_bias_raw_${dir}`];
    const filtered = byId[`turn360_bias_filtered_${dir}`];
    assert.ok(raw && filtered, dir);
    for (const c of [raw, filtered]) {
      const est = estimateBearingFromTurn(c.samples);
      assert.ok(est, c.id);
      assert.ok(Math.abs(est.bearingDeg - c.expected.bearingDeg) < 1e-4, c.id);
      assert.equal(c.rotation, dir, c.id);
      // signed bias == estimate - truth, wrapped to (-180, 180]
      const bias = ((est.bearingDeg - c.trueBearingDeg + 540) % 360) - 180;
      assert.ok(Math.abs(bias - c.expected.biasDeg) < 1e-3, `${c.id}: bias ${bias}`);
      assert.equal(Math.sign(c.expected.biasDeg), sign, `${c.id}: bias must follow the rotation`);
    }
    assert.ok(raw.expected.absBiasDeg <= 15, `raw ${dir} must stay unbiased: ${raw.expected.absBiasDeg}`);
    assert.ok(filtered.expected.absBiasDeg >= 30, `filtered ${dir} must show the lag: ${filtered.expected.absBiasDeg}`);
  }
});
