/**
 * Guards for the UWB bearing error budget (measurement contribution to 194edba9).
 *
 * These tests exist so the *finding* cannot rot silently: the claim "a constant heading offset cannot move the
 * arrow" is a property of the shipped code's structure, and if someone later changes the arrow to use a
 * different heading than the bearing was built from, this file must go red rather than the field report
 * quietly changing meaning.
 *
 *   node --test tools/ranging/bearing_error_budget.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULT_PITCH_DEG,
  deviceDirection,
  liveArrowDeg,
  relativeAzimuthDeg,
  rowAntennaOffset,
  rowHeadingOffset,
  rowPitchMeasured,
  rowPitchProjection,
  rowRangeRate,
  rowRangeStep,
  rowWedgeConfidence,
  rowYawDrift,
  rangeRateSigmaDeg,
  monteCarloRangeRate,
  wrap180,
} from './bearing_error_budget.mjs';

test('a constant heading offset cancels exactly in the live path (so it cannot be the cause)', () => {
  for (const offset of [0, 5, 10, 20, 30, 45, 180]) {
    for (const truth of [0, 37, 90, 180, 270]) {
      for (const azimuth of [0, 45, 90, 180, 270]) {
        const heading = (truth + offset) % 360;
        const bearing = (heading + azimuth) % 360; // worldBearing = heading + azimuth
        assert.equal(
          Math.abs(wrap180(liveArrowDeg(bearing, heading) - azimuth)) < 1e-9,
          true,
          `offset ${offset} truth ${truth} az ${azimuth}: the heading must not survive into the arrow`,
        );
      }
    }
  }
});

test('the row that prices the offset agrees: zero over the whole sweep, and only staleness leaks', () => {
  const row = rowHeadingOffset();
  assert.equal(row.liveErrorDeg, 0);
  assert.equal(row.perDistanceDeg.every((v) => v === 0), true);
  assert.equal(row.explainsSometimesOff, false);
  // What does leak is a heading that moved between building the bearing and drawing the arrow.
  assert.equal(row.staleTick[0].errorDeg, 9); // 45 deg/s * 0.2 s
  assert.equal(row.staleTick[1].errorDeg, 36); // 180 deg/s * 0.2 s
});

test('relativeAzimuthDeg matches the Swift formula at its fixed points', () => {
  for (const pitch of [0, 20, 45, 70]) {
    const p = (pitch * Math.PI) / 180;
    // a target horizontally straight ahead, for a phone held at this pitch
    assert.ok(Math.abs(relativeAzimuthDeg({ x: 0, y: Math.cos(p), z: -Math.sin(p) }, pitch)) < 1e-9);
    // to the right 90: the x axis, independent of pitch
    assert.ok(Math.abs(relativeAzimuthDeg({ x: 1, y: 0, z: 0 }, pitch) - 90) < 1e-9);
    // Degenerate only along the projection's OWN axis, (0, sin p, cos p) — that is what
    // minHorizontalProjection actually excludes. Note it is not "overhead in the world": which world
    // directions get refused depends on the assumed pitch, which is the same defect this file prices.
    assert.equal(
      relativeAzimuthDeg({ x: 0, y: Math.sin(p), z: Math.cos(p) }, pitch),
      null,
      `pitch ${pitch}: the projection axis must be refused, not guessed`,
    );
  }
});

test('deviceDirection is the inverse of the projection at the same pitch (so the sweep is fair)', () => {
  for (const pitch of [0, 20, 45, 70]) {
    for (const elevation of [0, 20, 50]) {
      for (const azimuth of [0, 20, 45, 90, 180, 300]) {
        const back = relativeAzimuthDeg(deviceDirection(azimuth, elevation, pitch), pitch);
        assert.ok(back != null, `pitch ${pitch} elev ${elevation} az ${azimuth} must project`);
        assert.ok(
          Math.abs(wrap180(back - azimuth)) < 1e-6,
          `pitch ${pitch} elev ${elevation} az ${azimuth} came back as ${back}`,
        );
      }
    }
  }
});

test('the pitch assumption is the only row that survives reachability with a large error', () => {
  const row = rowPitchProjection();
  // Worst case grows as the phone is held further from the assumed 45 deg and the peer is further off-axis.
  assert.ok(row.perDistanceDeg[0] > 90, 'close in, the projection can flip the arrow to the far side');
  assert.equal(row.signFlipAtDistanceM[0], true, '1 m with a 1.2 m height difference must flag the sign flip');
  // Typical (median over the grid) is what a user would actually experience.
  assert.ok(row.perDistanceMedianDeg[0] > 20 && row.perDistanceMedianDeg[0] < 35);
  assert.ok(row.perDistanceMedianDeg[2] < 10, 'at 5 m the same mistake is worth less than 10 deg');
  // A phone held at the assumed pitch is exact.
  for (const g of row.grid) {
    assert.equal(g.errors[0][2], 0, `${g.truePitchDeg} deg real, straight ahead: no error`);
  }
});

test('antenna offset is atan(b/d): invisible far, visible at 1 m, and never a fixed offset', () => {
  const row = rowAntennaOffset();
  const b10 = row.geometry[2];
  assert.deepEqual(b10.perDistanceDeg.map((v) => Math.round(v * 10) / 10), [5.7, 2.9, 1.1]);
  assert.equal(row.explainsSometimesOff, false);
});

test('a 0.2 m range step is a whole walker of fake range rate', () => {
  const row = rowRangeStep();
  assert.ok(Math.abs(row.spuriousRateMps - 1.0) < 1e-9); // 0.2 m in one 0.2 s sample
  assert.ok(row.asRateBearingDeg > 5, 'a 20 cm step must be worth more than a few degrees of bearing');
});

test('range-rate bearing degrades as 1/|dv| and the closed form matches the Monte Carlo', () => {
  const strong = rangeRateSigmaDeg({ sigmaRangeM: 0.1, dvRmsMps: 2, pairs: 20 }).sigmaDeg;
  const weak = rangeRateSigmaDeg({ sigmaRangeM: 0.1, dvRmsMps: 0.2, pairs: 20 }).sigmaDeg;
  assert.ok(Math.abs(weak / strong - 10) < 1e-6, 'ten times less relative motion is ten times worse');
  const mc = monteCarloRangeRate({ sigmaRangeM: 0.1, dvRmsMps: 2, pairs: 20 });
  const closed = rangeRateSigmaDeg({ sigmaRangeM: 0.1, dvRmsMps: 2, pairs: 20 }).sigmaDeg;
  // A half-normal's median is 0.674 sigma; the closed form must be the same within the MC's own noise.
  assert.ok(Math.abs(mc.medianDeg - 0.674 * closed) < 1.0, `mc ${mc.medianDeg} vs 0.674*${closed}`);
  const degenerate = rowRangeRate().degenerate;
  assert.ok(degenerate[0].sigmaDeg > 20, 'a peer that is nearly still must be priced above 20 deg');
});

test('the drawn cone understates any error above it (why a small error reads as a lie)', () => {
  const row = rowWedgeConfidence();
  // 0.3 m of halo at 2 m draws 8.5 deg; any true error above that is under-reported.
  assert.ok(Math.abs(row.understatedAboveDegAt2m - 8.53) < 0.05);
  assert.equal(row.drawn[1].coversTrueErrorDeg(5), true);
  assert.equal(row.drawn[1].coversTrueErrorDeg(20), false, 'a 20 deg error must not be shown as an 8.5 deg cone');
});

test('yaw drift grows as sqrt(t) and leaks into the arrow only through the hold window', () => {
  const row = rowYawDrift();
  const d = row.drift.find((x) => x.diffusionDeg2PerS === 2);
  assert.ok(Math.abs(d.sigma30sDeg - Math.sqrt(2 * 30)) < 1e-9);
  assert.ok(Math.abs(d.sigma60sDeg - Math.sqrt(2 * 60)) < 1e-9);
  assert.ok(d.sigma30sDeg > 4 * d.livePathErrorDeg, 'one tick of staleness is far smaller than 30 s of drift');
  assert.ok(d.holdErrorDeg < 6, 'the 5 s hold bounds how much drift can reach the arrow');
});

test('deterministic: the same seeds give the same numbers', () => {
  const a = monteCarloRangeRate({ sigmaRangeM: 0.1, dvRmsMps: 2, pairs: 20, trials: 50 });
  const b = monteCarloRangeRate({ sigmaRangeM: 0.1, dvRmsMps: 2, pairs: 20, trials: 50 });
  assert.deepEqual(a, b);
});

test('measuring the pitch buys at least 10x at every distance (the fix, priced like the cause)', () => {
  const assumed = rowPitchProjection();
  const measured = rowPitchMeasured();
  // Compare like with like: the assumed row's worst case is the same metric on the same grid.
  for (const [k, d] of [1, 2, 5].entries()) {
    const worstAssumed = [...assumed.grid.flatMap((g) => g.errors.map((e) => e[d]))]
      .filter(Number.isFinite)
      .reduce((a, b) => Math.max(a, b), 0);
    assert.ok(
      worstAssumed > 10 * measured.perDistanceDeg[k],
      `${d} m: assumed ${worstAssumed.toFixed(1)}° must be >10x the measured 2° residual ${measured.perDistanceDeg[k].toFixed(2)}°`,
    );
  }
});

test('the measured-pitch error is linear in the residual and shrinks with distance', () => {
  const row = rowPitchMeasured();
  // byDistance[distanceIndex][residualIndex]: rows are the residual sweep, columns the distance sweep.
  const byDistance = [0, 1, 2].map((k) => row.grid.map((g) => g.perDistanceDeg[k]));
  // Monotone in the residual at every distance...
  for (const series of byDistance) {
    assert.ok(series[0] < series[1] && series[1] < series[2], `residual ordering: ${series}`);
  }
  // ...linear to within the small-angle approximation (2° residual = 2x the 1° one, to 1%).
  assert.ok(Math.abs(byDistance[0][1] / byDistance[0][0] - 2) < 0.01,
            `1 m: 2° residual must be ~2x the 1° one, got ${byDistance[0][1] / byDistance[0][0]}`);
  // ...and smaller far away, because the elevation falls with distance.
  for (let r = 0; r < 3; r++) {
    assert.ok(byDistance[0][r] > byDistance[1][r] && byDistance[1][r] > byDistance[2][r],
              `distance ordering at residual index ${r}`);
  }
  // The shipping assumption (2° residual) keeps the arrow inside 3° of bearing at every distance.
  for (const v of row.perDistanceDeg) assert.ok(v < 3, `2° residual must stay under 3° of bearing, got ${v}`);
});

test('DEFAULT_PITCH_DEG mirrors RadarUWBCoordinator.defaultPitchRadians', () => {
  assert.equal(DEFAULT_PITCH_DEG, 45);
});
