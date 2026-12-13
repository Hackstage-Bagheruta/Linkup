#!/usr/bin/env node
/**
 * Generates golden test vectors for RADAR-WALK-1 (F8, task 8f2993c9):
 * `core/radar/traces/walk_vectors.json`.
 *
 * Groups:
 *  - `step_length`: the cadence -> step-length model.
 *  - `tracks`: dead-reckoned walks against a *different* truth model (per-step true length 0.7 m ± 8 % drawn
 *    from a seeded PRNG, plus heading noise), so a wrong step length or a broken heading filter shows up as a
 *    length/bearing error instead of cancelling out. Includes the F8 acceptance case: a straight 8 m walk.
 *  - `gate`: the aperture hysteresis (Schmitt trigger) on aperture sequences that sit on the 8 m threshold,
 *    with the flip count compared against a single-threshold implementation as the control.
 *  - `degraded`: the graceful-degradation ladder — old device / motion permission denied / too few steps /
 *    walked but not far enough / no heading source / no start position — the path that must be tested rather
 *    than assumed.
 *  - `feed_through`: the point of the whole task. The same RSSI samples are fed to the UNCHANGED
 *    `estimateFromWalk` twice: once with a 60 m-error GPS track (today's indoor behaviour) and once with the
 *    dead-reckoned track. The vectors record both, and `walk.test.mjs` asserts the PDR estimate lands inside
 *    its own stated accuracy while the GPS one does not.
 *
 * Deliberately NOT generated here: any change to `radar6_vectors.json` (64 plot cases / 15 log_bucket
 * entries) or to the warmth vectors. Walk aperture is a separate input; `walk.test.mjs` pins the plot and
 * log-bucket counts so a stray edit to them is caught on this branch.
 *
 * Usage:
 *   node core/radar/gen_walk.mjs          # write traces/walk_vectors.json
 *   node core/radar/gen_walk.mjs --check  # verify traces/walk_vectors.json is up to date
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  WALK,
  WALK_REASON,
  WALK_FALLBACK,
  stepLengthMeters,
  walkTrackFromSteps,
  trackLengthMeters,
  trackApertureMeters,
  newApertureGate,
  apertureGateStep,
  resolveWalkTrack,
} from './walk.mjs';
import { RSSI_EST, expectedRssiDbm, estimateFromWalk, haversineMeters, normalizeDegrees } from './rssi_est.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.join(__dirname, 'traces', 'walk_vectors.json');

const BASE_LAT = 43.9245; // Nibiru festival venue reference latitude
const BASE_LON = 28.6365;
const DEG_TO_RAD = Math.PI / 180;
const RAD_TO_DEG = 180 / Math.PI;

/** Deterministic Mulberry32 PRNG (same one the other generators use). */
function mulberry32(seed) {
  let a = seed >>> 0;
  return function next() {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function gaussian(rng, sigma) {
  const u1 = Math.max(1e-9, rng());
  const u2 = rng();
  return sigma * Math.sqrt(-2 * Math.log(u1)) * Math.cos(2 * Math.PI * u2);
}

function round(v, dp = 6) {
  if (!Number.isFinite(v)) return v;
  const f = Math.pow(10, dp);
  return Math.round(v * f) / f;
}

function xyToLatLon(x, y) {
  const cosLat = Math.cos(BASE_LAT * DEG_TO_RAD);
  return {
    lat: round(BASE_LAT + (y / WALK.earthRadiusM) * RAD_TO_DEG, 7),
    lon: round(BASE_LON + (x / (WALK.earthRadiusM * cosLat)) * RAD_TO_DEG, 7),
  };
}

function angleDiffDeg(a, b) {
  const d = Math.abs(normalizeDegrees(a) - normalizeDegrees(b));
  return d > 180 ? 360 - d : d;
}

/**
 * Synthesises a walk: the truth uses per-step lengths drawn from `trueLengthM ± trueLengthJitter`, the
 * estimator only ever sees the noisy headings and the cadence. Heading truth is a piecewise plan.
 */
function makeWalkCase({
  id,
  seed,
  legs,
  trueLengthM = 0.7,
  trueLengthJitter = 0.08,
  headingNoiseDeg = 6,
  cadence = WALK.defaultCadenceStepsPerMin,
  cadenceProfile = null,
  stepSpacingSec = 0.55,
  t0 = 1_797_100_000,
  withHeading = true,
  startXY = [0, 0],
}) {
  const rng = mulberry32(seed);
  // Expand the leg plan into per-step headings.
  const headings = [];
  for (const leg of legs) {
    for (let i = 0; i < leg.steps; i += 1) headings.push(normalizeDegrees(leg.headingDeg));
  }

  const steps = [];
  let x = startXY[0];
  let y = startXY[1];
  let t = t0;
  let trueDistance = 0;
  for (let i = 0; i < headings.length; i += 1) {
    const trueLen = trueLengthM + (rng() * 2 - 1) * trueLengthJitter;
    trueDistance += trueLen;
    const rad = headings[i] * DEG_TO_RAD;
    x += trueLen * Math.sin(rad); // heading 0 = north (+y), 90 = east (+x)
    y += trueLen * Math.cos(rad);
    const cad = cadenceProfile ? cadenceProfile(i, rng) : cadence;
    const step = { t: round(t, 3) };
    if (withHeading) step.headingDeg = round(normalizeDegrees(headings[i] + gaussian(rng, headingNoiseDeg)), 3);
    step.cadenceStepsPerMin = round(cad, 2);
    steps.push(step);
    t += stepSpacingSec;
  }

  const start = xyToLatLon(startXY[0], startXY[1]);
  const trueEnd = xyToLatLon(x, y);
  const trueBearingDeg = normalizeDegrees(
    (Math.atan2(x - startXY[0], y - startXY[1]) * RAD_TO_DEG + 360) % 360,
  );

  const pdr = walkTrackFromSteps(steps, { start });
  const apertureM = trackApertureMeters(pdr.track);
  const lastPoint = pdr.track[pdr.track.length - 1];
  const estimatedBearingDeg = lastPoint
    ? normalizeDegrees(
        (Math.atan2(
          (lastPoint.lon - start.lon) * Math.cos(BASE_LAT * DEG_TO_RAD),
          lastPoint.lat - start.lat,
        ) *
          RAD_TO_DEG +
          360) %
          360,
      )
    : null;

  const gate = apertureGateStep(newApertureGate(), apertureM);

  return {
    id,
    start,
    steps,
    trueLengthM: round(trueDistance, 4),
    trueEnd,
    trueBearingDeg: round(trueBearingDeg, 4),
    expected: {
      lengthM: round(pdr.lengthM, 4),
      lengthErrorM: round(Math.abs(pdr.lengthM - trueDistance), 4),
      apertureM: round(apertureM, 4),
      bearingDeg: estimatedBearingDeg == null ? null : round(estimatedBearingDeg, 4),
      bearingErrorDeg:
        estimatedBearingDeg == null ? null : round(angleDiffDeg(estimatedBearingDeg, trueBearingDeg), 4),
      endErrorM: lastPoint ? round(haversineMeters(lastPoint.lat, lastPoint.lon, trueEnd.lat, trueEnd.lon), 4) : null,
      degraded: pdr.degraded,
      reason: pdr.reason,
      gateOpen: gate.state.open,
    },
  };
}

function buildStepLength() {
  const out = [];
  for (let cadence = 40; cadence <= 150; cadence += 5) {
    out.push({ cadenceStepsPerMin: cadence, stepLengthM: round(stepLengthMeters(cadence), 6) });
  }
  // Clamping is behaviour too: absurd cadences must not produce absurd steps.
  out.push({ cadenceStepsPerMin: 0, stepLengthM: round(stepLengthMeters(0), 6) });
  out.push({ cadenceStepsPerMin: 400, stepLengthM: round(stepLengthMeters(400), 6) });
  return out;
}

function buildTracks() {
  return [
    // F8 acceptance case: a straight ~8 m walk.
    makeWalkCase({ id: 'walk_straight_8m', seed: 701, legs: [{ steps: 11, headingDeg: 0 }] }),
    makeWalkCase({ id: 'walk_straight_8m_east', seed: 702, legs: [{ steps: 11, headingDeg: 90 }] }),
    makeWalkCase({ id: 'walk_straight_20m_nw', seed: 703, legs: [{ steps: 28, headingDeg: 315 }] }),
    makeWalkCase({ id: 'walk_straight_4m_too_short', seed: 704, legs: [{ steps: 6, headingDeg: 45 }] }),
    // Just past the gate: aperture ~9.8 m > apertureOpenM, so this is the first walk that can answer.
    makeWalkCase({ id: 'walk_straight_10m_opens_gate', seed: 710, legs: [{ steps: 14, headingDeg: 135 }] }),
    makeWalkCase({ id: 'walk_l_turn_15m', seed: 705, legs: [{ steps: 14, headingDeg: 90 }, { steps: 7, headingDeg: 0 }] }),
    makeWalkCase({ id: 'walk_arc_12m', seed: 706, legs: [
      { steps: 5, headingDeg: 0 },
      { steps: 5, headingDeg: 45 },
      { steps: 5, headingDeg: 90 },
      { steps: 3, headingDeg: 135 },
    ] }),
    // Cadence changes during the walk (someone speeds up): the estimator only sees the reported cadence.
    makeWalkCase({
      id: 'walk_cadence_varies',
      seed: 707,
      legs: [{ steps: 20, headingDeg: 180 }],
      cadenceProfile: (i) => 70 + i * 3,
    }),
    // Heavy compass noise: worse, but must stay inside the ±30 deg acceptance cone.
    makeWalkCase({ id: 'walk_heading_noise_heavy', seed: 708, legs: [{ steps: 14, headingDeg: 200 }], headingNoiseDeg: 18 }),
    // No heading source at all (device without a usable rotation vector): length only, direction unknown.
    // Truth heading 90 while the fallback heading is 0, so the vector shows the 90 deg bearing error instead of
    // hiding it behind a coincidence.
    makeWalkCase({ id: 'walk_no_heading_source', seed: 709, legs: [{ steps: 15, headingDeg: 90 }], withHeading: false }),
  ];
}

function buildGate() {
  // Derived from the constants, not hand-tuned: when the open threshold moved to make room for the estimator's
  // margin, hard-coded "hovering" apertures stopped hovering around anything and the negative control silently
  // became vacuous (naive flips dropped to 0). Anything relative to the threshold cannot rot that way.
  const openM = WALK.apertureOpenM;
  const closeM = WALK.apertureCloseM;
  const sequences = [
    {
      id: 'gate_hovering_on_threshold',
      apertures: [-0.1, 0.1, -0.2, 0.05, -0.05, 0.02, -0.3, 0.3, -0.15, 0.01].map((d) => round(openM + d, 3)),
    },
    {
      id: 'gate_cross_up_then_down',
      apertures: [2, 5, round(openM + 0.2, 3), round(openM + 0.5, 3), round(closeM + 0.5, 3), round(closeM - 0.5, 3), 5],
    },
    { id: 'gate_never_opens', apertures: [1, 2, 3, round(closeM - 2, 3)] },
    {
      id: 'gate_holds_between_thresholds',
      apertures: [round(openM + 0.5, 3), round(closeM + 0.5, 3), round(closeM + 0.1, 3), round(closeM - 0.1, 3)],
    },
    { id: 'gate_single_sample_spike', apertures: [5, 5, round(openM + 0.4, 3), 5, 5] },
  ];
  return sequences.map(({ id, apertures }) => {
    let state = newApertureGate();
    const openFlags = [];
    let gatedFlips = 0;
    let naiveFlips = 0;
    let previousGated = false;
    let previousNaive = false;
    for (const a of apertures) {
      const step = apertureGateStep(state, a);
      state = step.state;
      openFlags.push(state.open);
      if (state.open !== previousGated) gatedFlips += 1;
      previousGated = state.open;
      // Control: the implementation this replaces — one threshold, re-decided from scratch every sample.
      const naive = a >= openM;
      if (naive !== previousNaive) naiveFlips += 1;
      previousNaive = naive;
    }
    return {
      id,
      apertures,
      expected: { openFlags, gatedFlips, naiveFlips, finalOpen: state.open },
    };
  });
}

function buildDegraded() {
  const goodGps = [
    { t: 1000, ...xyToLatLon(0, 0), accM: 4 },
    { t: 1020, ...xyToLatLon(20, 0), accM: 4 },
    { t: 1040, ...xyToLatLon(20, 20), accM: 4 },
  ];
  const badGps = [
    { t: 1000, ...xyToLatLon(0, 0), accM: 60 },
    { t: 1020, ...xyToLatLon(20, 0), accM: 60 },
  ];
  const fewSteps = [
    { t: 1000, headingDeg: 0, cadenceStepsPerMin: 100 },
    { t: 1001, headingDeg: 0, cadenceStepsPerMin: 100 },
  ];
  const shortWalk = [];
  for (let i = 0; i < 6; i += 1) {
    shortWalk.push({ t: 1000 + i, headingDeg: 90, cadenceStepsPerMin: 100 });
  }
  const fullWalk = [];
  // 16 steps: ~10.5 m of aperture once the first point is one step in, i.e. past the gate.
  for (let i = 0; i < 16; i += 1) {
    fullWalk.push({ t: 1000 + i, headingDeg: 45, cadenceStepsPerMin: 100 });
  }

  const cases = [
    // An old phone with no step detector, standing indoors. Nothing may be invented.
    { id: 'degraded_old_device_no_step_source', input: { steps: [], indoor: true }, opts: {} },
    // Motion permission denied looks exactly like "no sensor" from core's point of view — same honest reason.
    { id: 'degraded_motion_permission_denied', input: { steps: [], indoor: true }, opts: {} },
    // Same missing sensor, but outdoors with a genuinely good GPS track: fall back, and say why.
    { id: 'degraded_no_steps_but_good_gps_outdoor', input: { steps: [], gpsTrack: goodGps, indoor: false }, opts: {} },
    // Indoor GPS with 60 m error must NOT be smuggled in as a substitute.
    { id: 'degraded_indoor_gps_60m_error', input: { steps: [], gpsTrack: badGps, indoor: true }, opts: {} },
    { id: 'degraded_gps_worse_than_max_outdoor', input: { steps: [], gpsTrack: badGps, indoor: false }, opts: {} },
    { id: 'degraded_too_few_steps', input: { steps: fewSteps, start: xyToLatLon(0, 0) }, opts: {} },
    // Walked, but only ~4 m: below the aperture, so no ring yet — but the reason differs from "no sensor".
    { id: 'degraded_walked_but_below_aperture', input: { steps: shortWalk, start: xyToLatLon(0, 0) }, opts: {} },
    { id: 'degraded_below_aperture_falls_back_to_gps', input: { steps: shortWalk, start: xyToLatLon(0, 0), gpsTrack: goodGps }, opts: {} },
    { id: 'degraded_no_start_position', input: { steps: fullWalk }, opts: {} },
    // No heading source: usable (length is right), degraded, and flagged.
    { id: 'degraded_no_heading_source', input: { steps: fullWalk.map((s) => ({ t: s.t, cadenceStepsPerMin: 100 })), start: xyToLatLon(0, 0) }, opts: {} },
  ];

  return cases.map(({ id, input, opts }) => {
    const resolved = resolveWalkTrack(input, opts);
    return {
      id,
      input,
      opts,
      expected: {
        source: resolved.source,
        reason: resolved.reason,
        fallback: resolved.fallback,
        degraded: resolved.degraded,
        trackPoints: resolved.track.length,
        trackLengthM: round(trackLengthMeters(resolved.track), 4),
        apertureM: round(resolved.apertureM, 4),
        gateOpen: resolved.gate.open,
      },
    };
  });
}

/**
 * F8's actual claim, on identical RSSI samples and with `estimateFromWalk` UNCHANGED:
 *  - `pdr_vs_60m_gps`: a 60 m-error GPS track answers nothing at all indoors (the estimator refuses it as too
 *    ambiguous, because the finder's own accuracy alone exceeds `maxAmbiguousAccM`), while the dead-reckoned
 *    track answers inside its stated accuracy;
 *  - `gate_open_yields_answer`: whenever the gate says the aperture is good enough, the estimator really does
 *    answer — the property that keeps `apertureOpenM`'s margin honest.
 */
function makeFeedCase({ id, seed, startXY, endXY, count = 16, gpsSigmaM = 60, gpsAccM = 60, stepSpacingSec = 2 }) {
  const rng = mulberry32(seed);
  const friendXY = [0, 0];
  const friend = xyToLatLon(friendXY[0], friendXY[1]);
  const samples = [];
  const gpsTrack = [];
  const t0 = 1_797_100_000;

  for (let i = 0; i < count; i += 1) {
    const frac = count > 1 ? i / (count - 1) : 0;
    const x = startXY[0] + frac * (endXY[0] - startXY[0]);
    const y = startXY[1] + frac * (endXY[1] - startXY[1]);
    const t = t0 + i * stepSpacingSec;
    const d = Math.hypot(friendXY[0] - x, friendXY[1] - y);
    samples.push({ t: round(t, 3), rssi: round(expectedRssiDbm(d) + gaussian(rng, 2.5), 2) });
    const gps = xyToLatLon(x + gaussian(rng, gpsSigmaM), y + gaussian(rng, gpsSigmaM));
    gpsTrack.push({ t: round(t, 3), lat: gps.lat, lon: gps.lon, accM: gpsAccM });
  }

  const totalDist = Math.hypot(endXY[0] - startXY[0], endXY[1] - startXY[1]);
  const stepCount = Math.max(1, Math.round(totalDist / WALK.stepLengthM));
  const headingDeg = normalizeDegrees(
    (Math.atan2(endXY[0] - startXY[0], endXY[1] - startXY[1]) * RAD_TO_DEG + 360) % 360,
  );
  const pdrSteps = [];
  for (let i = 0; i < stepCount; i += 1) {
    pdrSteps.push({
      t: round(t0 + i * (stepSpacingSec * (count - 1)) / stepCount, 3),
      headingDeg: round(headingDeg, 3),
      cadenceStepsPerMin: 100,
    });
  }
  const start = xyToLatLon(startXY[0], startXY[1]);
  const pdrBuilt = walkTrackFromSteps(pdrSteps, { start });
  const resolved = resolveWalkTrack({ steps: pdrSteps, start, gpsTrack, indoor: true });

  const pdrEst = estimateFromWalk(samples, resolved.source === 'pdr' ? resolved.track : pdrBuilt.track);
  const gpsEst = estimateFromWalk(samples, gpsTrack);

  const describe = (est) =>
    est
      ? {
          lat: round(est.lat, 7),
          lon: round(est.lon, 7),
          accM: round(est.accM, 4),
          samplesUsed: est.samplesUsed,
          apertureM: round(est.apertureM, 4),
          errorM: round(haversineMeters(est.lat, est.lon, friend.lat, friend.lon), 4),
        }
      : null;

  const pdr = describe(pdrEst);
  const gps = describe(gpsEst);
  return {
    id,
    trueFriend: friend,
    samples,
    pdrSteps,
    pdrTrack: pdrBuilt.track,
    gpsTrack,
    expected: {
      resolvedSource: resolved.source,
      resolvedReason: resolved.reason,
      resolvedFallback: resolved.fallback,
      gateOpen: resolved.gate.open,
      aperturePdrM: round(trackApertureMeters(pdrBuilt.track), 4),
      apertureGpsM: round(trackApertureMeters(gpsTrack), 4),
      pdr,
      gps,
      pdrWithinAcc: pdr ? pdr.errorM <= pdr.accM : null,
      gpsWithinAcc: gps ? gps.errorM <= gps.accM : null,
    },
  };
}

function buildFeedThrough() {
  return [
    makeFeedCase({ id: 'feed_through_pdr_vs_60m_gps', seed: 801, startXY: [9, -9], endXY: [0, 3] }),
    makeFeedCase({ id: 'feed_through_gate_open_yields_answer', seed: 802, startXY: [0, -10], endXY: [0, 0.5] }),
  ];
}

function buildVectors() {
  return {
    schema: 'linkup-radar-walk-vectors-v1',
    task: 'RADAR-WALK-1 (F8) 8f2993c9',
    generator: 'node core/radar/gen_walk.mjs',
    float_tolerance: 1e-4,
    constants: WALK,
    reasons: WALK_REASON,
    rssi_est_contract: {
      minTrackApertureM: RSSI_EST.minTrackApertureM,
      minWalkSamples: RSSI_EST.minWalkSamples,
      apertureOpenM: WALK.apertureOpenM,
      apertureCloseM: WALK.apertureCloseM,
    },
    step_length: buildStepLength(),
    tracks: buildTracks(),
    gate: buildGate(),
    degraded: buildDegraded(),
    feed_through: buildFeedThrough(),
  };
}

const payload = `${JSON.stringify(buildVectors(), null, 2)}\n`;
if (process.argv.includes('--check')) {
  const current = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (current !== payload) {
    console.error('walk_vectors.json is out of date; run: node core/radar/gen_walk.mjs');
    process.exit(1);
  }
  console.log('walk_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, payload, 'utf8');
  console.log(`Wrote ${OUT_PATH}`);
}
