/**
 * FIND-COMPASS (877f0fd0): replays core/radar/traces/compass_vectors.json against `compass.mjs`, and holds the
 * one rule the whole feature exists to protect — the arrow appears ONLY when the bearing is known.
 *
 * node --test core/radar/compass.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { COMPASS, COMPASS_MODE, DISTANCE_TEXT, distanceText, findCompassState, newCompassState, wedgeDeg } from './compass.mjs';
import { RADAR6, normalizeDegrees } from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'compass_vectors.json'), 'utf8'));

test('constants match the shared contract', () => {
  assert.deepEqual(COMPASS, V.constants);
  // The compass gate is radar.mjs's F2 rule, borrowed rather than re-invented: if that moves, this moves.
  assert.equal(COMPASS.maxHeadingAccuracyDeg, RADAR6.compassMaxAccuracyDeg);
  assert.equal(COMPASS.arrowEnterTicks, 2);
  assert.equal(COMPASS.arrowExitSec, 5);
});

test('every single-tick vector replay exactly', () => {
  for (const c of V.cases) {
    const out = findCompassState(c.input);
    assert.equal(out.mode, c.expected.mode, `${c.id}: mode`);
    assert.equal(out.arrowDeg, c.expected.arrowDeg, `${c.id}: arrowDeg`);
    assert.equal(out.label, c.expected.label, `${c.id}: label`);
    assert.equal(out.precisionM, c.expected.precisionM, `${c.id}: precisionM`);
    assert.deepEqual(out.state, c.expected.state, `${c.id}: state for the next tick`);
  }
});

test('every hysteresis sequence replays tick by tick, threading the state', () => {
  assert.ok(V.sequences.length > 0);
  for (const seq of V.sequences) {
    let state = newCompassState();
    for (const tick of seq.ticks) {
      const out = findCompassState({ ...tick.input, prevState: state });
      state = out.state;
      assert.equal(out.mode, tick.expected.mode, `${seq.id} @${tick.tick}: mode`);
      assert.equal(out.arrowDeg, tick.expected.arrowDeg, `${seq.id} @${tick.tick}: arrowDeg`);
      assert.equal(out.label, tick.expected.label, `${seq.id} @${tick.tick}: label`);
      assert.equal(out.precisionM, tick.expected.precisionM, `${seq.id} @${tick.tick}: precisionM`);
    }
  }
});

// --- the invariants the feature is FOR -------------------------------------------------------------------
// These are not restatements of the code: each one would fail if the rule were dropped, and the vectors above
// include cases on both sides of every boundary (the negative control at the end proves that).

test('the arrow angle is computed from the current bearing or held from a known one — never invented', () => {
  let arrows = 0;
  let held = 0;
  for (const c of V.cases) {
    if (c.expected.mode !== COMPASS_MODE.arrow) continue;
    arrows += 1;
    const plot = c.input.plot;
    assert.equal(plot.kind, 'point', `${c.id}: an arrow was drawn for a ${plot.kind} row`);
    const acc = c.input.headingAccuracyDeg;
    assert.ok(
      acc == null || (acc >= 0 && acc <= RADAR6.compassMaxAccuracyDeg),
      `${c.id}: an arrow was drawn with heading accuracy ${acc} (max ${RADAR6.compassMaxAccuracyDeg})`,
    );
    assert.ok(Number.isFinite(c.input.headingDeg), `${c.id}: an arrow was drawn with no heading`);

    if (plot.bearingKnown === true) {
      // The needle is the geometry, to the degree: no smoothing, no scaling, no fudge.
      assert.equal(
        c.expected.arrowDeg,
        normalizeDegrees(plot.bearingDeg - c.input.headingDeg),
        `${c.id}: arrowDeg is not the relative bearing (bearing - heading)`,
      );
    } else {
      // The hysteresis hold. Only legal while a known angle is fresh, the compass is usable and the GPS is not
      // contradicted — otherwise this is an invented arrow pointing at nothing.
      held += 1;
      assert.notEqual(plot.rssiOverride, true, `${c.id}: a contradicted GPS fix must not hold an arrow`);
      assert.equal(c.input.prevState.mode, COMPASS_MODE.arrow, `${c.id}: held an arrow without being in arrow mode`);
      // The hold re-projects the held ABSOLUTE bearing onto the CURRENT heading. Storing the drawn (relative)
      // angle instead passes every static vector and still points the wrong way the moment the user turns.
      assert.equal(
        c.expected.arrowDeg,
        normalizeDegrees(c.input.prevState.lastBearingDeg - c.input.headingDeg),
        `${c.id}: held angle is not the last known bearing seen from the current heading`,
      );
      assert.ok(
        c.input.now - c.input.prevState.lastKnownAt <= COMPASS.arrowExitSec,
        `${c.id}: held an angle older than arrowExitSec`,
      );
    }
  }
  assert.ok(arrows > 0, 'no arrow case at all: the invariant would pass vacuously');
  assert.ok(held > 0, 'no held-arrow case at all: the hysteresis half of the invariant is untested');
});

test('arrowDeg is present exactly in arrow mode, and is a normalised relative bearing', () => {
  for (const c of V.cases) {
    if (c.expected.mode === COMPASS_MODE.arrow) {
      assert.ok(Number.isFinite(c.expected.arrowDeg), `${c.id}: arrow mode without an angle`);
      assert.ok(c.expected.arrowDeg >= 0 && c.expected.arrowDeg < 360, `${c.id}: arrowDeg ${c.expected.arrowDeg} is not [0,360)`);
    } else {
      assert.equal(c.expected.arrowDeg, null, `${c.id}: a non-arrow mode must not carry an angle`);
    }
  }
});

test('no_data is never latched: it reports immediately and clears the state', () => {
  for (const c of V.cases) {
    if (c.expected.mode !== COMPASS_MODE.noData) continue;
    assert.equal(c.expected.state.mode, COMPASS_MODE.noData, `${c.id}: state disagrees with the reported mode`);
    assert.equal(c.expected.state.lastBearingDeg, null, `${c.id}: a bearing survived a no_data tick`);
    assert.equal(c.expected.state.knownStreak, 0, `${c.id}: a streak survived a no_data tick`);
  }
});

test('the hysteresis hold covers a flickering bearing but never a bad compass or a contradicted GPS', () => {
  const arrowTicks = V.sequences.find((s) => s.id === 'boundary_flicker_does_not_flip_every_tick');
  assert.ok(arrowTicks, 'the flicker sequence is part of the contract');
  const modes = arrowTicks.ticks.map((t) => t.expected.mode);
  const flips = modes.filter((m, i) => i > 0 && m !== modes[i - 1]).length;
  assert.ok(flips <= 1, `a bearing on the boundary flipped ${flips} times in ${modes.length} ticks — the hold is gone`);

  const degraded = V.sequences.find((s) => s.id === 'compass_degrading_mid_find');
  const afterBadCompass = degraded.ticks.find((t) => t.tick === 2);
  assert.equal(afterBadCompass.expected.mode, COMPASS_MODE.lookAround,
    'a bad compass must switch to look_around immediately: the arrow angle is computed from that heading');

  const overridden = V.cases.find((c) => c.id === 'r6_rssi_override_plot_is_look_around');
  assert.equal(overridden.expected.mode, COMPASS_MODE.lookAround,
    'an RSSI-contradicted GPS fix has no usable bearing, so there is nothing to point at');
});

test('prevState is read, not ignored (negative control)', () => {
  const secondTick = V.cases.find((c) => c.id === 'arrow_second_tick_far_and_accurate');
  const fresh = findCompassState({ ...secondTick.input, prevState: newCompassState() });
  assert.equal(fresh.mode, COMPASS_MODE.lookAround, 'a fresh state must not jump straight to an arrow');
  const threaded = findCompassState(secondTick.input);
  assert.equal(threaded.mode, COMPASS_MODE.arrow, 'the same tick with its real history must show the arrow');
});

test('the held arrow follows the phone when it turns (review 877f0fd0)', () => {
  // The bug this pins: holding the drawn angle while the heading changes leaves the needle at the old screen
  // angle. Two ticks with bearing 90 / heading 0 enter the arrow at 90; then the bearing is lost and the phone
  // turns 90° per tick. The needle must read 0, then 270 — not 90 every time.
  const seq = V.sequences.find((s) => s.id === 'hold_follows_the_turned_heading');
  assert.ok(seq, 'the turned-heading sequence is part of the contract');
  const shown = seq.ticks.map((t) => (t.expected.mode === COMPASS_MODE.arrow ? t.expected.arrowDeg : null));
  assert.deepEqual(shown, [null, 90, 0, 270, null], 'the held needle must track the current heading, then expire');

  // Same rule, one tick at a time, straight from the vectors.
  const turned = V.cases.find((c) => c.id === 'hold_heading_turned_90_deg_from_last_known');
  assert.equal(turned.expected.mode, COMPASS_MODE.arrow, 'a turned phone still holds the arrow');
  assert.equal(turned.expected.arrowDeg, 0, 'bearing 90 with the heading turned to 90 is dead ahead');
  assert.equal(turned.expected.state.lastBearingDeg, 90, 'the state keeps the absolute bearing, not the angle');
});

test('#9044 bands group replays: distance text and wedge', () => {
  assert.ok(V.bands.text.length >= 9 && V.bands.ticks.length >= 3);
  for (const c of V.bands.text) {
    assert.equal(distanceText(c.input.plot), c.expected.distanceText, c.id);
    assert.equal(wedgeDeg(c.input.plot), c.expected.wedgeDeg, c.id);
  }
  for (const c of V.bands.ticks) {
    const out = findCompassState(c.input);
    for (const k of ['mode', 'arrowDeg', 'distanceText', 'wedgeDeg']) assert.equal(out[k], c.expected[k], `${c.id}.${k}`);
  }
});

test('#9044: never "close by" for a GPS point; a 50 m halo is "distance uncertain"; a wide wedge hides the arrow', () => {
  for (const c of V.bands.text) if (c.input.plot.kind === 'point') assert.notEqual(c.expected.distanceText, 'close by', c.id);
  for (const c of V.cases) if (c.input.plot && c.input.plot.kind === 'point') assert.notEqual(c.expected.distanceText, 'close by', c.id);
  const t = Object.fromEntries(V.bands.text.map((c) => [c.id, c]));
  assert.equal(t.uncertain_poor_halo_50m_close_by_never.expected.distanceText, DISTANCE_TEXT.uncertain);
  const k = Object.fromEntries(V.bands.ticks.map((c) => [c.id, c]));
  assert.equal(k.wedge_26deg_too_wide_look_around.expected.mode, COMPASS_MODE.lookAround);
  assert.equal(k.wedge_24_9deg_still_arrow.expected.mode, COMPASS_MODE.arrow);
  assert.equal(COMPASS.maxWedgeDeg, 25);
});
