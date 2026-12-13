import test from 'node:test';
import assert from 'node:assert/strict';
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
import { RSSI_EST, estimateFromWalk, haversineMeters, normalizeDegrees } from './rssi_est.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'walk_vectors.json'), 'utf8'));
const R6 = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'radar6_vectors.json'), 'utf8'));
const TOL = V.float_tolerance;

/** F8's acceptance numbers, in one place so a reviewer can see them plainly. */
const ACCEPT = Object.freeze({
  lengthToleranceM: 1.0, // "straight 8 m walk -> track length 8 +- 1 m"
  bearingToleranceDeg: 30.0, // "bearing estimate within +-30 deg in simulation"
});

function near(actual, expected, tol, msg) {
  assert.ok(Number.isFinite(actual), `${msg}: actual ${actual} not finite`);
  assert.ok(Math.abs(actual - expected) <= tol, `${msg}: ${actual} != ${expected} (tol ${tol})`);
}

/**
 * Bearing from one point to another on the local tangent plane (north = +y, east = +x), which is the
 * convention the vectors are generated in: longitude is scaled by cos(lat) before the atan2. Computing it
 * without that factor is a ~0.7 deg error at this latitude, which is exactly what the first run caught.
 */
function localBearingDeg(from, to) {
  const cosLat = Math.cos((from.lat * Math.PI) / 180);
  const east = (to.lon - from.lon) * cosLat;
  const north = to.lat - from.lat;
  return normalizeDegrees((Math.atan2(east, north) * 180) / Math.PI + 360);
}

function angleDiffDeg(a, b) {
  const d = Math.abs(normalizeDegrees(a) - normalizeDegrees(b));
  return d > 180 ? 360 - d : d;
}

test('WALK constants match the golden vectors, and the gate stays a real hysteresis', () => {
  for (const [k, v] of Object.entries(V.constants)) {
    assert.deepEqual(WALK[k], v, `constant ${k}`);
  }
  // Live contract against the estimator this feeds (not a pinned literal): the gate must open *above* the
  // aperture `estimateFromWalk` demands, otherwise it can report "we have a track" and still get nothing back.
  assert.ok(
    WALK.apertureOpenM > RSSI_EST.minTrackApertureM,
    `apertureOpenM ${WALK.apertureOpenM} must exceed RSSI_EST.minTrackApertureM ${RSSI_EST.minTrackApertureM}`,
  );
  assert.ok(WALK.apertureOpenM - RSSI_EST.minTrackApertureM <= 1.5, 'the margin must stay a margin, not a detour');
  assert.ok(WALK.apertureCloseM < WALK.apertureOpenM, 'close must be below open, or it is not a Schmitt trigger');
  assert.equal(stepLengthMeters(WALK.cadenceRefStepsPerMin), WALK.stepLengthM, 'reference step length');
});

test('step length follows cadence and clamps at both ends', () => {
  for (const c of V.step_length) {
    near(stepLengthMeters(c.cadenceStepsPerMin), c.stepLengthM, 1e-9, `cadence ${c.cadenceStepsPerMin}`);
  }
  // Monotone in cadence between the clamps: a faster walker takes longer strides, never shorter.
  let previous = Number.NEGATIVE_INFINITY;
  for (const c of V.step_length) {
    if (c.cadenceStepsPerMin <= 0 || c.cadenceStepsPerMin >= 400) continue;
    assert.ok(c.stepLengthM >= previous - 1e-9, `step length must not decrease at cadence ${c.cadenceStepsPerMin}`);
    previous = c.stepLengthM;
  }
  // A missing/absurd cadence is *unknown*, not "standing still": it takes the reference step length, which is
  // also what the vector records. A huge cadence clamps at the top instead of inventing 2 m strides.
  assert.equal(stepLengthMeters(0), WALK.stepLengthM, 'an unreported cadence falls back to the reference length');
  assert.equal(stepLengthMeters(Number.NaN), WALK.stepLengthM, 'NaN cadence is treated as missing');
  assert.equal(stepLengthMeters(400), WALK.maxStepLengthM, 'absurd cadence cannot produce absurd strides');
});

test('dead-reckoned tracks replay deterministically', () => {
  for (const c of V.tracks) {
    const pdr = walkTrackFromSteps(c.steps, { start: c.start });
    near(pdr.lengthM, c.expected.lengthM, TOL, `${c.id} lengthM`);
    assert.equal(pdr.stepsUsed, c.steps.length, `${c.id} stepsUsed`);
    assert.equal(pdr.reason, c.expected.reason, `${c.id} reason`);
    assert.equal(pdr.degraded, c.expected.degraded, `${c.id} degraded`);
    near(trackApertureMeters(pdr.track), c.expected.apertureM, TOL, `${c.id} apertureM`);
    assert.equal(apertureGateStep(newApertureGate(), c.expected.apertureM).state.open, c.expected.gateOpen, `${c.id} gate`);

    const last = pdr.track[pdr.track.length - 1];
    near(haversineMeters(last.lat, last.lon, c.trueEnd.lat, c.trueEnd.lon), c.expected.endErrorM, TOL, `${c.id} endErrorM`);
    near(angleDiffDeg(localBearingDeg(c.start, last), c.trueBearingDeg), c.expected.bearingErrorDeg, 1e-3, `${c.id} bearingErrorDeg`);
  }
});

test('F8 acceptance: every headed walk is within +-1 m of its true length and +-30 deg of its true bearing', () => {
  let checked = 0;
  for (const c of V.tracks) {
    // The heading-less case has no trustworthy bearing at all; it is asserted on its own below.
    if (c.expected.reason !== WALK_REASON.ok) continue;
    const pdr = walkTrackFromSteps(c.steps, { start: c.start });
    assert.ok(
      Math.abs(pdr.lengthM - c.trueLengthM) <= ACCEPT.lengthToleranceM,
      `${c.id}: length ${pdr.lengthM} vs true ${c.trueLengthM} exceeds +-${ACCEPT.lengthToleranceM} m`,
    );
    const last = pdr.track[pdr.track.length - 1];
    const err = angleDiffDeg(localBearingDeg(c.start, last), c.trueBearingDeg);
    assert.ok(err <= ACCEPT.bearingToleranceDeg, `${c.id}: bearing error ${err} deg exceeds +-${ACCEPT.bearingToleranceDeg}`);
    checked += 1;
  }
  assert.ok(checked >= 8, `expected at least 8 headed walk cases, checked ${checked}`);
});

test('F8 acceptance, nominal case: a straight 8 m walk reads 8 +- 1 m', () => {
  const c = V.tracks.find((x) => x.id === 'walk_straight_8m');
  assert.ok(c, 'walk_straight_8m must exist');
  const pdr = walkTrackFromSteps(c.steps, { start: c.start });
  assert.ok(Math.abs(pdr.lengthM - 8.0) <= ACCEPT.lengthToleranceM, `nominal 8 m walk read ${pdr.lengthM} m`);
  assert.ok(
    Math.abs(pdr.lengthM - c.trueLengthM) <= ACCEPT.lengthToleranceM,
    `and it matches the simulated truth ${c.trueLengthM} m`,
  );
});

test('without a heading source the length is right, the direction is not, and that is flagged', () => {
  const c = V.tracks.find((x) => x.id === 'walk_no_heading_source');
  assert.ok(c, 'walk_no_heading_source must exist');
  const pdr = walkTrackFromSteps(c.steps, { start: c.start });
  assert.equal(pdr.degraded, true, 'a heading-less track is degraded');
  assert.equal(pdr.reason, WALK_REASON.noHeading);
  assert.ok(
    Math.abs(pdr.lengthM - c.trueLengthM) <= ACCEPT.lengthToleranceM,
    'distance walked is still honest without a compass',
  );
  for (const p of pdr.track) assert.equal(p.accM, WALK.noHeadingAccM, 'every point carries the no-heading accuracy');
  // The 90 deg truth-vs-fallback difference is the point: nothing may present this direction as known.
  assert.ok(c.expected.bearingErrorDeg >= 45, 'the vector must show the direction is genuinely unknown');
});

test('aperture hysteresis: open at the requirement, hold in between, close well below', () => {
  for (const g of V.gate) {
    let state = newApertureGate();
    const openFlags = [];
    let flips = 0;
    let previous = false;
    for (const a of g.apertures) {
      const step = apertureGateStep(state, a);
      state = step.state;
      openFlags.push(state.open);
      if (state.open !== previous) flips += 1;
      previous = state.open;
    }
    assert.deepEqual(openFlags, g.expected.openFlags, `${g.id} open flags`);
    assert.equal(flips, g.expected.gatedFlips, `${g.id} gated flips`);
    assert.equal(state.open, g.expected.finalOpen, `${g.id} final state`);
    // The property that matters: hysteresis never flips more often than the single-threshold version.
    assert.ok(
      flips <= g.expected.naiveFlips,
      `${g.id}: gated ${flips} flips > naive ${g.expected.naiveFlips}`,
    );
  }
});

test('the aperture does not breathe on a noisy threshold (9 flips before, 1 with hysteresis)', () => {
  const g = V.gate.find((x) => x.id === 'gate_hovering_on_threshold');
  assert.ok(g, 'the hovering case is the one that proved the defect');
  assert.ok(g.expected.naiveFlips >= 8, 'the control must actually flap, or this test proves nothing');
  assert.equal(g.expected.gatedFlips, 1, 'one transition for the whole hovering sequence');
  // Every aperture in that sequence is in the hysteresis band or above the open threshold.
  for (const a of g.apertures) assert.ok(a >= WALK.apertureCloseM, 'the case is a genuine hover, not a collapse');
});

test('degradation ladder: each missing capability reports its own honest reason', () => {
  for (const c of V.degraded) {
    const got = resolveWalkTrack(c.input, c.opts);
    assert.equal(got.source, c.expected.source, `${c.id} source`);
    assert.equal(got.reason, c.expected.reason, `${c.id} reason`);
    assert.equal(got.fallback, c.expected.fallback, `${c.id} fallback`);
    assert.equal(got.degraded, c.expected.degraded, `${c.id} degraded`);
    assert.equal(got.track.length, c.expected.trackPoints, `${c.id} trackPoints`);
    near(trackLengthMeters(got.track), c.expected.trackLengthM, TOL, `${c.id} trackLengthM`);
    near(got.apertureM, c.expected.apertureM, TOL, `${c.id} apertureM`);
    assert.equal(got.gate.open, c.expected.gateOpen, `${c.id} gate`);
  }
});

test('no step source at all: old device and denied motion permission are both "no_step_source", never a guess', () => {
  // This is the path the task says must be tested rather than assumed. Two distinct real causes, one honest
  // answer, and an empty track — the caller gets a reason it can put in the UI instead of a crooked ring.
  for (const id of ['degraded_old_device_no_step_source', 'degraded_motion_permission_denied']) {
    const c = V.degraded.find((x) => x.id === id);
    assert.ok(c, `${id} must exist`);
    const got = resolveWalkTrack(c.input, c.opts);
    assert.equal(got.source, 'none');
    assert.equal(got.reason, WALK_REASON.noStepSource);
    assert.equal(got.degraded, true);
    assert.deepEqual(got.track, [], 'nothing invented without steps');
    assert.equal(estimateFromWalk([{ t: 1, rssi: -60 }], got.track), null, 'and the estimator gets nothing to chew on');
  }
});

test('indoor GPS is refused as a substitute, good outdoor GPS is allowed, and the reason never blurs', () => {
  const indoor = resolveWalkTrack({ steps: [], indoor: true, gpsTrack: V.degraded.find((x) => x.id === 'degraded_indoor_gps_60m_error').input.gpsTrack });
  assert.equal(indoor.source, 'none', 'indoors, a bad GPS track must not be smuggled in as an own-track');
  assert.equal(indoor.fallback, WALK_FALLBACK.indoor);
  assert.deepEqual(indoor.track, []);

  const outdoor = V.degraded.find((x) => x.id === 'degraded_no_steps_but_good_gps_outdoor');
  const good = resolveWalkTrack(outdoor.input, outdoor.opts);
  assert.equal(good.source, 'gps', 'a genuinely good GPS track may stand in outdoors');
  assert.equal(good.reason, WALK_REASON.noStepSource, 'the reason still names the missing sensor, not the fallback');

  const poor = V.degraded.find((x) => x.id === 'degraded_gps_worse_than_max_outdoor');
  const bad = resolveWalkTrack(poor.input, poor.opts);
  assert.equal(bad.source, 'none', 'a 60 m-accuracy track is not good enough anywhere');
  assert.equal(bad.fallback, WALK_FALLBACK.poorAccuracy);
});

test('walked but not far enough is a different answer from "no sensor"', () => {
  const short = V.degraded.find((x) => x.id === 'degraded_walked_but_below_aperture');
  const got = resolveWalkTrack(short.input, short.opts);
  assert.equal(got.reason, WALK_REASON.belowAperture, 'the UI can say "keep walking" only if this is distinct');
  assert.equal(got.gate.open, false);
  const few = V.degraded.find((x) => x.id === 'degraded_too_few_steps');
  assert.equal(resolveWalkTrack(few.input, few.opts).reason, WALK_REASON.tooFewSteps);
});

test('the gate state carries across calls, so hysteresis survives a single tick', () => {
  // Walking back and forth across the threshold on consecutive ticks must not re-open the estimate.
  const start = V.degraded.find((x) => x.id === 'degraded_walked_but_below_aperture').input.start;
  const steps = [];
  for (let i = 0; i < 16; i += 1) steps.push({ t: 1000 + i, headingDeg: 0, cadenceStepsPerMin: 100 });
  const first = resolveWalkTrack({ steps, start }, {}, newApertureGate());
  assert.equal(first.gate.open, true, 'a ~10.5 m walk opens the gate');
  // A shorter walk whose aperture lands INSIDE the band [closeM, openM): the gate must hold, not flutter.
  const inBandSteps = steps.slice(0, 12); // 11 intervals x 0.7 m = 7.7 m aperture
  const second = resolveWalkTrack({ steps: inBandSteps, start }, {}, first.gate);
  assert.ok(
    second.apertureM > WALK.apertureCloseM && second.apertureM < WALK.apertureOpenM,
    `the middle case must sit in the band, aperture was ${second.apertureM}`,
  );
  assert.equal(second.gate.open, true, 'inside the hysteresis band the gate holds');
  // Walk back below the close threshold and only then does it let go.
  const collapsed = resolveWalkTrack({ steps: steps.slice(0, 6), start }, {}, first.gate);
  assert.ok(collapsed.apertureM < WALK.apertureCloseM, 'the collapse case must be genuinely below the close threshold');
  assert.equal(collapsed.gate.open, false, 'below closeM the gate releases');
});

test('feed-through: the unchanged estimator answers from PDR where the 60 m GPS track answers nothing', () => {
  const f = V.feed_through.find((x) => x.id === 'feed_through_pdr_vs_60m_gps');
  assert.ok(f, 'the F8 comparison case must exist');
  const pdr = estimateFromWalk(f.samples, f.pdrTrack);
  const gps = estimateFromWalk(f.samples, f.gpsTrack);

  assert.ok(pdr, 'a dead-reckoned track must produce an estimate indoors');
  near(pdr.lat, f.expected.pdr.lat, TOL, 'pdr lat');
  near(pdr.lon, f.expected.pdr.lon, TOL, 'pdr lon');
  const pdrErrorM = haversineMeters(pdr.lat, pdr.lon, f.trueFriend.lat, f.trueFriend.lon);
  assert.ok(pdrErrorM <= pdr.accM, `PDR estimate ${pdrErrorM} m outside its stated accM ${pdr.accM}`);
  assert.ok(pdrErrorM <= 5.0, `PDR estimate should be inside a few metres indoors, got ${pdrErrorM}`);

  // Today's indoor behaviour: the GPS track is refused as too ambiguous (the finder's own accuracy alone is
  // 60 m, above RSSI_EST.maxAmbiguousAccM), i.e. no ring at all. The vector records it rather than claiming a
  // wrong answer, and the test asserts the refusal so a future estimator change shows up here.
  assert.equal(gps, null, 'a 60 m-error GPS track must not produce a confident indoor answer');
  assert.equal(f.expected.gps, null, 'and the vector must record that refusal');
  assert.ok(
    f.expected.apertureGpsM > RSSI_EST.minTrackApertureM,
    'the GPS track has aperture but not accuracy: this is why the accuracy gate exists',
  );
});

test('whenever the gate says the aperture is good enough, the estimator really answers', () => {
  const f = V.feed_through.find((x) => x.id === 'feed_through_gate_open_yields_answer');
  assert.ok(f, 'the gate-implies-answer case must exist');
  assert.equal(f.expected.gateOpen, true);
  assert.equal(f.expected.resolvedSource, 'pdr');
  const est = estimateFromWalk(f.samples, f.pdrTrack);
  assert.ok(est, 'an open gate must not coexist with a refusal from estimateFromWalk');
  assert.ok(est.apertureM >= RSSI_EST.minTrackApertureM, `aperture ${est.apertureM} below the estimator requirement`);
});

test('this branch leaves the plot and the RSSI bound alone (64 plot cases, 15 log buckets, 10 bound cases)', () => {
  // Walk aperture is a separate input: it must not have moved a single plot case, log bucket or bound case. The
  // byte-level proof is `node core/radar/gen_radar3.mjs --check` plus `git diff origin/main` on the file; these
  // structural assertions catch the accident that survives review.
  assert.equal(R6.plot.length, 64, 'radar6 plot cases');
  assert.equal(R6.log_buckets.plots.length, 15, 'radar6 log_bucket entries');
  assert.equal(R6.rssi_bound.length, 10, 'F1 RSSI bound cases');
  assert.equal(R6.generator, 'node core/radar/gen_radar3.mjs', 'the plot vectors are still owned by gen_radar3');
});
