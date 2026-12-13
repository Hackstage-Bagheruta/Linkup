#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/radar/traces/compass_vectors.json, the shared
 * FIND-COMPASS vectors (877f0fd0) for iOS and Android. Every expected value comes from compass.mjs.
 *
 *   node core/radar/gen_compass.mjs          # write
 *   node core/radar/gen_compass.mjs --check  # verify, exit 1 on drift
 *
 * Ports replay `cases` (one Find tick, with the prevState the caller would have) and `sequences` (ordered
 * ticks, threading `state` from one tick to the next, which is where the arrow/look_around hysteresis lives).
 * Two kinds of case, deliberately mixed: plots built field by field (each F2 input isolated, so a failure
 * names the rule) and plots produced by `plotR6` from a real GPS scenario (so the join between the r6 rule and
 * the compass screen is pinned too, not just the compass arithmetic).
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { COMPASS, COMPASS_MODE, DISTANCE_TEXT, distanceText, findCompassState, newCompassState, wedgeDeg } from './compass.mjs';
import { plotR6, RADAR6 } from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'compass_vectors.json');

/** A point plot as `plotR6` returns it; only the fields this module reads are spelled out. */
function point(o = {}) {
  return {
    kind: 'point',
    source: 'gps',
    bearingDeg: o.bearingDeg ?? 90,
    bearingKnown: o.bearingKnown ?? true,
    distanceM: o.distanceM ?? 40,
    trueDistanceM: o.trueDistanceM ?? 40,
    haloM: o.haloM ?? 8,
    label: o.label ?? '40 m',
    labelKind: o.labelKind ?? 'exact',
    clamped: false,
    rangeM: null,
    rssiOverride: o.rssiOverride ?? false,
    own: { lat: 44.476798, lon: 26.062843, accuracyM: o.ownAccM ?? 6 },
    peer: { lat: 44.47715, lon: 26.062843, accuracyM: o.peerAccM ?? 6 },
  };
}

const listRow = (distanceM, label) => ({
  kind: 'list',
  source: 'rssi',
  distanceM,
  label: label ?? (distanceM == null ? 'Nearby, no direction' : `Nearby, no direction (~${Math.round(distanceM)} m)`),
});

/** Sala Halo-ish scenario for the `plotR6`-derived cases. */
const NOW = 1000;
const OWN = { lat: 44.476798, lon: 26.062843, accuracyM: 6, age: 1 };
const peerAt = (metresNorth) => ({
  lat: 44.476798 + metresNorth / 111_320,
  lon: 26.062843,
  accuracyM: 6,
  rxAt: NOW - 2,
});

const rawCases = [
  // --- the F2 gate: the arrow appears only when the bearing is known, and only after the enter hysteresis
  ['arrow_second_tick_far_and_accurate', {
    plot: point({ bearingDeg: 90, distanceM: 40, haloM: 8, label: '40 m' }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 90 },
  }],
  ['arrow_far_45m_halo8', {
    plot: point({ bearingDeg: 45, distanceM: 45, haloM: 8, label: '45 m' }),
    headingDeg: 45, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 4, lastKnownAt: NOW - 1, lastBearingDeg: 45 },
  }],
  ['first_tick_still_look_around', {
    plot: point({ bearingDeg: 90, distanceM: 40, haloM: 8 }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
  ['close_bearing_unknown_look_around', {
    plot: point({ bearingDeg: 90, bearingKnown: false, distanceM: 0, trueDistanceM: 12, haloM: 14, label: 'close by', labelKind: 'close' }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
  ['poor_own_accuracy_no_arrow', {
    plot: point({ bearingDeg: 120, bearingKnown: false, ownAccM: 24, haloM: 25, label: 'close by', labelKind: 'close' }),
    headingDeg: 120, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 0, lastKnownAt: null, lastBearingDeg: null },
  }],
  ['poor_peer_accuracy_no_arrow', {
    plot: point({ bearingDeg: 200, bearingKnown: false, peerAccM: 22, haloM: 23, label: 'close by', labelKind: 'close' }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: null },
  }],
  ['compass_exactly_45_deg_usable', {
    plot: point({ bearingDeg: 270, distanceM: 60, haloM: 10, label: '60 m' }),
    headingDeg: 180, headingAccuracyDeg: RADAR6.compassMaxAccuracyDeg, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 270 },
  }],
  ['compass_46_deg_not_usable', {
    plot: point({ bearingDeg: 270, distanceM: 60, haloM: 10, label: '60 m' }),
    headingDeg: 180, headingAccuracyDeg: RADAR6.compassMaxAccuracyDeg + 1, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 270 },
  }],
  ['compass_accuracy_unknown_counts_usable', {
    plot: point({ bearingDeg: 10, distanceM: 80, haloM: 9, label: '80 m' }),
    headingDeg: 0, headingAccuracyDeg: null, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 10 },
  }],
  ['heading_missing_no_arrow', {
    plot: point({ bearingDeg: 10, distanceM: 80, haloM: 9 }),
    headingDeg: null, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 10 },
  }],
  // --- the hysteresis hold: one bad tick must not blank the screen, but a stale needle must not persist
  ['hold_arrow_through_one_bad_tick', {
    plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW + 2,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 5, lastKnownAt: NOW, lastBearingDeg: 90 },
  }],
  ['hold_boundary_exactly_5s_still_arrow', {
    plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW + COMPASS.arrowExitSec,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 5, lastKnownAt: NOW, lastBearingDeg: 133 },
  }],
  ['hold_expires_after_5s_look_around', {
    plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW + COMPASS.arrowExitSec + 1,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 5, lastKnownAt: NOW, lastBearingDeg: 133 },
  }],
  // --- the hold follows the heading (review 877f0fd0, alex-claude): a user turns the phone while looking, so the
  // held needle is recomputed from the absolute bearing and the CURRENT heading, never from the last screen angle.
  ['hold_heading_turned_90_deg_from_last_known', {
    // bearing 90 with heading 0 drew the needle at +90; the phone turns 90° during the hold -> the needle now
    // reads 0 (dead ahead). A stored relative angle would still say 90 and point 90° to the left.
    plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }),
    headingDeg: 90, headingAccuracyDeg: 10, now: NOW + 2,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 5, lastKnownAt: NOW, lastBearingDeg: 90 },
  }],
  ['hold_heading_turned_180_wraps_not_negative', {
    // held bearing 10, heading 180 -> normalizeDegrees(10 - 180) = 190, never -170.
    plot: point({ bearingDeg: 10, bearingKnown: false, label: 'close by', labelKind: 'close' }),
    headingDeg: 180, headingAccuracyDeg: 10, now: NOW + 2,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 5, lastKnownAt: NOW, lastBearingDeg: 10 },
  }],
  // --- no data: nothing to point at, never latched
  ['no_plot_no_data', { plot: null, headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState() }],
  ['list_without_distance_no_data', {
    plot: listRow(null), headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
  ['list_with_distance_look_around', {
    plot: listRow(25), headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.arrow, knownStreak: 3, lastKnownAt: NOW, lastBearingDeg: 45 },
  }],
  // --- label and precision honesty (F3): the halo is never printed as a distance
  ['close_point_precision_is_halo', {
    plot: point({ bearingKnown: false, haloM: 25, label: 'close by', labelKind: 'close', trueDistanceM: 20 }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
  ['exact_point_precision_is_halo', {
    plot: point({ bearingDeg: 0, distanceM: 55, trueDistanceM: 55, haloM: 11, label: '55 m' }),
    headingDeg: 350, headingAccuracyDeg: 5, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 350 },
  }],
  // --- relative bearing arithmetic wraps, it does not go negative
  ['arrow_wraps_350_minus_10', {
    plot: point({ bearingDeg: 350, distanceM: 70, haloM: 9 }),
    headingDeg: 10, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 350 },
  }],
  ['arrow_wraps_10_minus_350', {
    plot: point({ bearingDeg: 10, distanceM: 70, haloM: 9 }),
    headingDeg: 350, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 10 },
  }],
  // --- the join with r6: the plot is produced by plotR6, so F1/F2 and the compass cannot drift apart
  ['r6_far_accurate_plot_gives_arrow', {
    plot: plotR6({ now: NOW, own: OWN, peer: peerAt(60), headingAccuracyDeg: 10 }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
    prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 1, lastKnownAt: NOW - 1, lastBearingDeg: 0 },
  }],
  ['r6_close_plot_is_look_around', {
    plot: plotR6({ now: NOW, own: OWN, peer: peerAt(6), headingAccuracyDeg: 10 }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
  ['r6_rssi_override_plot_is_look_around', {
    plot: plotR6({ now: NOW, own: OWN, peer: peerAt(150), rssiDbm: -60, rssiAgeSec: 1, headingAccuracyDeg: 10 }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
  ['r6_bad_compass_plot_is_look_around', {
    plot: plotR6({ now: NOW, own: OWN, peer: peerAt(60), headingAccuracyDeg: 90 }),
    headingDeg: 0, headingAccuracyDeg: 90, now: NOW, prevState: newCompassState(),
  }],
  ['r6_no_peer_fix_is_list', {
    plot: plotR6({ now: NOW, own: OWN, peer: null, rssiDistanceM: 30 }),
    headingDeg: 0, headingAccuracyDeg: 10, now: NOW, prevState: newCompassState(),
  }],
];

const cases = rawCases.map(([id, input]) => {
  const out = findCompassState(input);
  return {
    id,
    input: {
      plot: input.plot,
      headingDeg: input.headingDeg ?? null,
      headingAccuracyDeg: input.headingAccuracyDeg ?? null,
      now: input.now ?? NOW,
      prevState: input.prevState ?? newCompassState(),
    },
    expected: { mode: out.mode, arrowDeg: out.arrowDeg, label: out.label, precisionM: out.precisionM, distanceText: out.distanceText, wedgeDeg: out.wedgeDeg, state: out.state },
  };
});

/** #9044 (human lead 2026-12-13): honest distance bands + ±sigma wedge. A separate group so ports that predate it
 *  keep replaying `cases`/`sequences` unchanged; every port of #9044 must replay this group too. */
const bandPlots = [
  ['measured_45m_halo8', point({ distanceM: 45, trueDistanceM: 45, haloM: 8 })],
  ['measured_just_over_2u', point({ distanceM: 20.5, trueDistanceM: 20.5, haloM: 10, bearingKnown: true })],
  ['right_here_upper_1_8m', point({ distanceM: 0.6, trueDistanceM: 0.6, haloM: 1.2, bearingKnown: false, label: 'close by', labelKind: 'close' })],
  ['nearby_upper_9m', point({ distanceM: 4, trueDistanceM: 4, haloM: 5, bearingKnown: false, label: '~4 m', labelKind: 'approx' })],
  ['same_area_upper_24m', point({ distanceM: 12, trueDistanceM: 12, haloM: 12, bearingKnown: false, label: 'close by', labelKind: 'close' })],
  ['uncertain_upper_over_25m', point({ distanceM: 20, trueDistanceM: 20, haloM: 15, bearingKnown: false, label: '~20 m', labelKind: 'approx' })],
  ['uncertain_poor_halo_50m_close_by_never', point({ distanceM: 40, trueDistanceM: 40, haloM: 50, bearingKnown: false, label: 'close by', labelKind: 'close' })],
  ['uncertain_poor_halo_30m_small_d', point({ distanceM: 1, trueDistanceM: 1, haloM: 30, bearingKnown: false, label: 'close by', labelKind: 'close' })],
  ['list_row_keeps_rssi_label', listRow(8)],
];
const bands = {
  text: bandPlots.map(([id, plot]) => ({ id, input: { plot }, expected: { distanceText: distanceText(plot), wedgeDeg: wedgeDeg(plot) } })),
  ticks: [
    ['wedge_10deg_arrow', { plot: point({ bearingDeg: 30, distanceM: 45, trueDistanceM: 45, haloM: 8 }), headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
      prevState: { mode: COMPASS_MODE.arrow, knownStreak: 3, lastKnownAt: NOW - 1, lastBearingDeg: 30 } }],
    ['wedge_26deg_too_wide_look_around', { plot: point({ bearingDeg: 30, distanceM: 41, trueDistanceM: 41, haloM: 20, bearingKnown: true }), headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
      prevState: { mode: COMPASS_MODE.lookAround, knownStreak: 3, lastKnownAt: NOW - 1, lastBearingDeg: 30 } }],
    ['wedge_24_9deg_still_arrow', { plot: point({ bearingDeg: 30, distanceM: 43, trueDistanceM: 43, haloM: 19.95, bearingKnown: true }), headingDeg: 0, headingAccuracyDeg: 10, now: NOW,
      prevState: { mode: COMPASS_MODE.arrow, knownStreak: 3, lastKnownAt: NOW - 1, lastBearingDeg: 30 } }],
  ].map(([id, input]) => {
    const out = findCompassState(input);
    return { id, input, expected: { mode: out.mode, arrowDeg: out.arrowDeg, distanceText: out.distanceText, wedgeDeg: out.wedgeDeg } };
  }),
};


/** Ordered ticks, threading the state: this is where arrow ↔ look_around hysteresis is actually pinned. */
const rawSequences = [
  ['enter_after_two_good_ticks_then_exit_after_five_seconds', [
    { tick: 0, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
    { tick: 1, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
    { tick: 2, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
    { tick: 4, plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 0 },
    { tick: 8, plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 0 },
    { tick: 9, plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 0 },
    { tick: 10, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
    { tick: 11, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
  ]],
  ['boundary_flicker_does_not_flip_every_tick', [
    { tick: 0, plot: point({ bearingDeg: 180 }), headingDeg: 0 },
    { tick: 1, plot: point({ bearingDeg: 180 }), headingDeg: 0 },
    { tick: 2, plot: point({ bearingDeg: 180, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 0 },
    { tick: 3, plot: point({ bearingDeg: 180 }), headingDeg: 0 },
    { tick: 4, plot: point({ bearingDeg: 180, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 0 },
    { tick: 5, plot: point({ bearingDeg: 180 }), headingDeg: 0 },
    { tick: 6, plot: point({ bearingDeg: 180, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 0 },
  ]],
  ['hold_follows_the_turned_heading', [
    // Two good ticks enter the arrow at +90, then the bearing is lost and the phone is turned 90° per tick. The
    // held needle has to track the heading: 90 -> 0 -> 270, and blank to look_around once the 5 s are up.
    { tick: 0, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
    { tick: 1, plot: point({ bearingDeg: 90 }), headingDeg: 0 },
    { tick: 2, plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 90 },
    { tick: 3, plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 180 },
    { tick: 7, plot: point({ bearingDeg: 90, bearingKnown: false, label: 'close by', labelKind: 'close' }), headingDeg: 270 },
  ]],
  ['compass_degrading_mid_find', [
    { tick: 0, plot: point({ bearingDeg: 45 }), headingDeg: 0, headingAccuracyDeg: 10 },
    { tick: 1, plot: point({ bearingDeg: 45 }), headingDeg: 0, headingAccuracyDeg: 10 },
    { tick: 2, plot: point({ bearingDeg: 45 }), headingDeg: 0, headingAccuracyDeg: 60 },
    { tick: 6, plot: point({ bearingDeg: 45 }), headingDeg: 0, headingAccuracyDeg: 60 },
    { tick: 7, plot: point({ bearingDeg: 45 }), headingDeg: 0, headingAccuracyDeg: 10 },
    { tick: 8, plot: point({ bearingDeg: 45 }), headingDeg: 0, headingAccuracyDeg: 10 },
  ]],
];

const sequences = rawSequences.map(([id, script]) => {
  let state = newCompassState();
  const ticks = script.map((step) => {
    // The input is serialised with the tick: a port replays the whole sequence from the file alone, threading
    // `state` that `findCompassState` returned on the previous tick.
    const input = {
      plot: step.plot,
      headingDeg: step.headingDeg,
      headingAccuracyDeg: step.headingAccuracyDeg ?? 10,
      now: NOW + step.tick,
    };
    const out = findCompassState({ ...input, prevState: state });
    state = out.state;
    return {
      tick: step.tick,
      input,
      expected: { mode: out.mode, arrowDeg: out.arrowDeg, label: out.label, precisionM: out.precisionM, distanceText: out.distanceText, wedgeDeg: out.wedgeDeg },
    };
  });
  return { id, ticks };
});

const doc = {
  spec: 'docs/spec/FIND-COMPASS.md (task 877f0fd0, user decision 2026-12-13 method 2)',
  generator: 'node core/radar/gen_compass.mjs',
  /** Arrow angles are exact degrees; the HALO/plot numbers behind them are rounded upstream. */
  float_tolerance: 1e-6,
  constants: COMPASS,
  cases,
  sequences,
  bands,
};

const text = JSON.stringify(doc, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) {
    console.error('compass_vectors.json drift: run node core/radar/gen_compass.mjs');
    process.exit(1);
  }
  console.log('compass_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)}`);
}
