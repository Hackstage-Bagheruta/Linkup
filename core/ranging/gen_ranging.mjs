#!/usr/bin/env node
/**
 * RANGING-FUSION vectors (task 29064dc5). Writes `traces/ranging_vectors.json`; `--check` verifies it is
 * current and exits non-zero if it is not, which is what `tools/check_vectors.mjs` discovers and runs.
 *
 * What is pinned here, and why each block exists:
 *   geometry     — the exact triangle tests, including the impossible triple and the sliver. These are the
 *                  vectors that fail if someone deletes the "no triangle when the ranges cannot be the sides
 *                  of any triangle" refusal.
 *   branches     — BOTH embeddings of every solved triangle, with their separation. Pinned as a PAIR on
 *                  purpose: a port that returns one branch has to delete a field to do it, and that is a diff
 *                  a reviewer sees.
 *   peers        — the gauge table: no datum, a bearing only, both datums. The arrow column is the product.
 *   contradictions — three phones (no culprit) and five phones (detected, still no culprit).
 *   connectivity — the iPhone island (Q4), as `canRange` plus a per-node verdict.
 *   mirrors      — reflection invariance at N = 3, 4, 20. The fourth-answer, as a vector rather than prose.
 *   simulation   — every number `docs/research/RANGING-FUSION.md` quotes that is SIMULATED, regenerated here
 *                  from the same seeded LCG. If the document and the vectors ever disagree, the document is
 *                  wrong; that is the point of pinning them.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  EDGE_FAMILIES,
  EDGE_SOURCES,
  FUSION_REASONS,
  HANDEDNESS_DATUMS,
  NODE_KINDS,
  RANGING,
  ROTATION_DATUMS,
  bearingSigmaDeg,
  branchBearings,
  canRange,
  components,
  fuseCrowd,
  gaugeAmbiguity,
  identifyBadPair,
  mirrorCheck,
  normalizeDatum,
  normalizeEdge,
  redundancy,
  solvePeer,
  staleSigmaM,
  triangleAdmissible,
} from './fusion.mjs';
import { mirrorInvariance, tables } from './fusion_sim.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const VECTORS_PATH = path.resolve(__dirname, './traces/ranging_vectors.json');

/** Equilateral triple with the finder at the origin and the peer on +x: the friendliest possible crowd. */
const equilateral = (side) => ({ ab: side, ac: side, bc: side });

function geometryVectors() {
  const cases = [
    { id: 'equilateral_10_sigma_2_is_a_triangle', sides: equilateral(10), sigmaM: 2.0 },
    { id: 'equilateral_3_sigma_2_is_too_thin_to_have_a_shape', sides: equilateral(3), sigmaM: 2.0 },
    { id: 'equilateral_3_sigma_0_15_is_a_triangle', sides: equilateral(3), sigmaM: 0.15 },
    { id: 'paper_triangle_3_4_5_exact', sides: { ab: 3, ac: 4, bc: 5 }, sigmaM: 0.15 },
    // 1 + 1 < 5: no triangle exists in ANY arithmetic. The refusal must not depend on sigma.
    { id: 'impossible_1_1_5', sides: { ab: 1, ac: 1, bc: 5 }, sigmaM: 2.0 },
    { id: 'impossible_1_1_5_zero_sigma_still_refuses', sides: { ab: 1, ac: 1, bc: 5 }, sigmaM: 0 },
    // Exactly degenerate: a + b = c. Boundary, and a boundary is not a triangle.
    { id: 'collinear_3_4_7_is_not_a_triangle', sides: { ab: 3, ac: 4, bc: 7 }, sigmaM: 0.15 },
    // A real but very thin triangle: circles graze, shape undetermined.
    { id: 'sliver_20_20_0_5', sides: { ab: 20, ac: 20, bc: 0.5 }, sigmaM: 0.15 },
    { id: 'zero_length_side_refuses', sides: { ab: 0, ac: 4, bc: 4 }, sigmaM: 0.15 },
  ];
  return cases.map((c) => ({ ...c, actual: triangleAdmissible(c.sides, c.sigmaM) }));
}

function branchVectors() {
  const cases = [
    { id: 'equilateral_10_both_branches_120_apart', sides: equilateral(10), bearingDeg: 0 },
    { id: 'peer_on_the_datum_line_separation_is_zero', sides: { ab: 10, ac: 10, bc: 0.0000001 }, bearingDeg: 0 },
    { id: 'bearing_45_rotates_both_branches', sides: equilateral(10), bearingDeg: 45 },
  ];
  return cases.map((c) => ({ ...c, actual: branchBearings(c.sides, c.bearingDeg) }));
}

function peerVectors() {
  const cases = [
    { id: 'no_datum_no_arrow', sides: equilateral(10), sigmaM: 2.0, datum: {} },
    { id: 'bearing_without_handedness_refuses_equilateral', sides: equilateral(10), sigmaM: 2.0, datum: { rotation: 'bearing' } },
    { id: 'both_datums_but_sigma_above_gate_refuses', sides: equilateral(10), sigmaM: 2.0, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 } },
    { id: 'both_datums_and_good_sigma_draws_the_arrow', sides: equilateral(10), sigmaM: 1.0, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 } },
    { id: 'ble_cs_sigma_makes_the_crowd_arrow_grade', sides: equilateral(5), sigmaM: 0.15, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 } },
    { id: 'negative_branch_is_a_different_bearing', sides: equilateral(10), sigmaM: 1.0, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: -1 } },
    { id: 'absolute_anchors_pin_both_gauges', sides: equilateral(10), sigmaM: 1.0, datum: { handedness: 'absolute_anchors' } },
    { id: 'impossible_triangle_has_no_arrow_whatever_the_datum', sides: { ab: 1, ac: 1, bc: 5 }, sigmaM: 0.15, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 } },
    { id: 'stale_range_20s_inflates_sigma_past_the_gate', sides: equilateral(10), sigmaM: 1.0, ageSec: 20, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 } },
  ];
  return cases.map((c) => ({
    ...c,
    actual: solvePeer({ ...c.sides, sigmaM: c.sigmaM, ageSec: c.ageSec ?? 0, datum: c.datum }),
  }));
}

function contradictionVectors() {
  const tri = (a, b, c) => [
    { a: 'F', b: 'P', rangeM: a, source: 'nan_rtt' },
    { a: 'F', b: 'Q', rangeM: b, source: 'nan_rtt' },
    { a: 'P', b: 'Q', rangeM: c, source: 'nan_rtt' },
  ];
  const cases = [
    { id: 'three_phones_one_bad_pair_is_detected_and_nobody_is_blamed', nodes: ['F', 'P', 'Q'], edges: tri(10, 10, 25), sigmaM: 2.0 },
    { id: 'three_phones_good_triangle_is_fine', nodes: ['F', 'P', 'Q'], edges: tri(10, 10, 10), sigmaM: 2.0 },
    { id: 'three_phones_sliver_is_degenerate_not_contradictory', nodes: ['F', 'P', 'Q'], edges: tri(10, 10, 0.5), sigmaM: 1.0 },
  ];
  // Five phones on a circle of radius r: complete graph, one edge inflated.
  const onCircle = (n, radius, inflate) => {
    const ids = Array.from({ length: n }, (_, i) => `p${i}`);
    const pos = new Map(ids.map((id, i) => [id, { x: radius * Math.cos((2 * Math.PI * i) / n), y: radius * Math.sin((2 * Math.PI * i) / n) }]));
    const edges = [];
    for (let i = 0; i < n; i += 1) {
      for (let j = i + 1; j < n; j += 1) {
        const a = pos.get(ids[i]);
        const b = pos.get(ids[j]);
        edges.push({
          a: ids[i],
          b: ids[j],
          rangeM: Math.hypot(a.x - b.x, a.y - b.y) + (i === 0 && j === 1 ? inflate : 0),
          source: 'nan_rtt',
        });
      }
    }
    return { ids, edges };
  };
  const radius5 = 10 / (2 * Math.sin(Math.PI / 5));
  const clean5 = onCircle(5, radius5, 0);
  const dirty5 = onCircle(5, radius5, 20);
  cases.push({ id: 'five_phones_clean_is_consistent_and_unnamed', nodes: clean5.ids, edges: clean5.edges, sigmaM: 2.0 });
  cases.push({ id: 'five_phones_one_pair_off_by_20m_is_detected_and_unnamed', nodes: dirty5.ids, edges: dirty5.edges, sigmaM: 2.0 });
  return cases.map((c) => ({ ...c, actual: identifyBadPair(c) }));
}

function connectivityVectors() {
  const iphoneCase = {
    nodes: [
      { id: 'F', kind: 'android_nan' },
      { id: 'P', kind: 'android_nan' },
      { id: 'Q', kind: 'android_nan' },
      { id: 'I', kind: 'iphone_ble' },
    ],
    edges: [
      { a: 'F', b: 'P', rangeM: 10, source: 'nan_rtt' },
      { a: 'F', b: 'Q', rangeM: 10, source: 'nan_rtt' },
      { a: 'P', b: 'Q', rangeM: 10, source: 'nan_rtt' },
    ],
    finder: 'F',
  };
  return {
    families: EDGE_FAMILIES,
    canRange: [
      { a: 'android_nan', b: 'android_nan', expected: true },
      { a: 'iphone_uwb', b: 'iphone_uwb', expected: true },
      { a: 'iphone_uwb', b: 'android_nan', expected: false },
      { a: 'iphone_ble', b: 'android_nan', expected: false },
      { a: 'iphone_ble', b: 'iphone_ble', expected: false },
      { a: 'android_cs', b: 'android_nan', expected: true },
    ].map((row) => ({ ...row, actual: canRange(row.a, row.b) })),
    components: components({ nodes: ['F', 'P', 'Q', 'I'], edges: iphoneCase.edges }),
    iphoneCrowdNoDatum: fuseCrowd({ ...iphoneCase, datum: {} }),
    iphoneCrowdWithFullDatum: fuseCrowd({ ...iphoneCase, datum: { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 } }),
  };
}

function mirrorVectors() {
  return [3, 4, 20].map((phones) => ({ phones, actual: mirrorInvariance({ phones, spacingM: 10, sigmaM: 0 }) }));
}

function redundancyVectors() {
  return [2, 3, 4, 5, 6, 8, 20].map((phones) => ({ phones, actual: redundancy({ phones }) }));
}

function ambiguityVectors() {
  const rows = [
    { id: 'nothing_known_both_gauges_free', knownPoints: [], knownDirectionsDeg: [] },
    { id: 'one_measured_direction_pins_rotation_only', knownPoints: [], knownDirectionsDeg: [63.4] },
    { id: 'two_parallel_directions_still_one_line', knownPoints: [], knownDirectionsDeg: [63.4, 63.4] },
    { id: 'two_non_parallel_directions_pin_both', knownPoints: [], knownDirectionsDeg: [63.4, 120] },
    { id: 'one_known_position_leaves_the_mirror', knownPoints: [{ x: 10, y: 6 }], knownDirectionsDeg: [] },
    { id: 'collinear_positions_share_a_line', knownPoints: [{ x: 10, y: 6 }, { x: 20, y: 12 }], knownDirectionsDeg: [] },
    { id: 'non_collinear_positions_pin_both', knownPoints: [{ x: 10, y: 6 }, { x: 4, y: 9 }], knownDirectionsDeg: [] },
  ];
  return rows.map((r) => ({ ...r, actual: gaugeAmbiguity(r) }));
}

function gaugeVectors() {
  return [
    { id: 'nothing_declared', datum: {}, expected: normalizeDatum({}) },
    { id: 'bearing_only', datum: { rotation: 'bearing' }, expected: normalizeDatum({ rotation: 'bearing' }) },
    { id: 'absolute_anchors_imply_rotation', datum: { handedness: 'absolute_anchors' }, expected: normalizeDatum({ handedness: 'absolute_anchors' }) },
  ];
}

function staleVectors() {
  return [
    { sigmaM: 2.0, ageSec: 0 },
    { sigmaM: 2.0, ageSec: 1 },
    { sigmaM: 2.0, ageSec: 5 },
    { sigmaM: 0.15, ageSec: 10 },
  ].map((c) => ({ ...c, actual: staleSigmaM(c.sigmaM, c.ageSec) }));
}

function sigmaVectors() {
  const cases = [];
  for (const sigmaM of [0.15, 0.3, 1.0, 2.0]) {
    for (const sideM of [3, 4, 10, 20]) {
      cases.push({ sigmaM, sideM, actual: bearingSigmaDeg(equilateral(sideM), { sigmaM }) });
    }
  }
  return cases;
}

export function buildVectors() {
  return {
    task: '29064dc5',
    title: 'RANGING-FUSION — a crowd of phones ranging every pair',
    constants: {
      uwb_sigma_m: RANGING.uwbSigmaM,
      ble_cs_sigma_m: RANGING.bleCsSigmaM,
      nan_rtt_sigma_m: RANGING.nanRttSigmaM,
      staleness_v_max_mps: RANGING.stalenessVMaxMps,
      walk_min_leg_m: RANGING.walkMinLegM,
      walk_min_turn_deg: RANGING.walkMinTurnDeg,
      arrow_max_bearing_sigma_deg: RANGING.arrowMaxBearingSigmaDeg,
      compass_max_accuracy_deg: RANGING.compassMaxAccuracyDeg,
      contradiction_sigmas: RANGING.contradictionSigmas,
      min_altitude_sigmas: RANGING.minAltitudeSigmas,
      max_edges: RANGING.maxEdges,
    },
    enums: {
      reasons: [...FUSION_REASONS],
      edge_sources: [...EDGE_SOURCES],
      node_kinds: [...NODE_KINDS],
      rotation_datums: [...ROTATION_DATUMS],
      handedness_datums: [...HANDEDNESS_DATUMS],
    },
    geometry: geometryVectors(),
    branches: branchVectors(),
    peers: peerVectors(),
    contradictions: contradictionVectors(),
    connectivity: connectivityVectors(),
    mirrors: mirrorVectors(),
    redundancy: redundancyVectors(),
    gauges: gaugeVectors(),
    ambiguity: ambiguityVectors(),
    stale: staleVectors(),
    sigma: sigmaVectors(),
    simulation: tables(),
  };
}

function main() {
  const json = `${JSON.stringify(buildVectors(), null, 2)}\n`;
  const check = process.argv.includes('--check');
  if (check) {
    const current = fs.existsSync(VECTORS_PATH) ? fs.readFileSync(VECTORS_PATH, 'utf8') : null;
    if (current !== json) {
      console.error('core/ranging/traces/ranging_vectors.json is out of date; run: node core/ranging/gen_ranging.mjs');
      process.exitCode = 1;
      return;
    }
    console.log('core/ranging/traces/ranging_vectors.json is current');
    return;
  }
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, json);
  console.log(`wrote ${path.relative(process.cwd(), VECTORS_PATH)} (${json.length} bytes)`);
}

if (process.argv[1] && process.argv[1].endsWith('gen_ranging.mjs')) main();
