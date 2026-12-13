#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/heatmap/traces/heatgrid_vectors.json, the shared
 * HEAT-GRID v2 vectors (488d678a) for iOS and Android. Every expected value comes from grid.mjs.
 *
 *   node core/heatmap/gen_heatgrid.mjs          # write
 *   node core/heatmap/gen_heatgrid.mjs --check  # verify, exit 1 on drift
 *
 * Groups:
 *  - cells       coordinate -> cell id, every boundary the field can hit (0, ±1, 449/450, ±90° lat, ±180° lon)
 *  - bboxes      cell id -> half-open box, with the half-open claim ASSERTED (a fix at max belongs to the next
 *                cell), not merely recorded
 *  - aggregation reporter sets -> per-cell level / 'insufficient', including the privacy floor and MAD
 *  - lookup      the three UI states (no_data / insufficient / ok) for one cell
 *  - payloads    the v2 payload bytes, and one named rejection per malformed field
 *
 * The 50 m edge is the case that fails in the field, so the vector set always contains a pair of fixes 1 µ°
 * apart that straddle an edge, and a pair 449 µ° apart that do not.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  GRID,
  aggregateCells,
  cellBbox,
  cellOf,
  cellSizeMetersAt,
  decodeGridPayload,
  encodeGridPayload,
  lookupCell,
  unpackCell,
} from './grid.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'heatgrid_vectors.json');

const NOW = 1_797_126_000;
const hex = (bytes) => Buffer.from(bytes).toString('hex');

// --- cells: coordinates, and every edge that matters ------------------------------------------------
const CELL_FIXES = [
  ['origin_0_0', 0, 0],
  ['one_microdeg_north', 1, 0],
  ['one_microdeg_west_of_origin', 0, -1],
  ['negative_both', -1, -1],
  ['last_microdeg_of_cell_0', 449, 449],
  ['first_microdeg_of_cell_1', 450, 450],
  ['one_before_the_edge_449', 449, -451],
  ['one_after_the_edge_450', 450, -450],
  ['negative_edge_minus_450', -450, -450],
  ['negative_edge_minus_451', -451, -451],
  ['quarter_cell_offsets_same_cell', 225, 225],
  ['cell_edge_apart_different_cell', 450, 450],
  ['venue_halo_real_center', 44_476_798, 26_062_843],
  ['venue_nibiru_center', 43_964_269, 28_642_998],
  // The domain is HALF-OPEN, so the last legal fix is one micro-degree short of +90/+180 and the first is
  // exactly -90/-180. The inclusive values are recorded below as named rejections instead.
  ['north_pole_last_microdeg', 89_999_999, 0],
  ['south_pole_first_microdeg', -90_000_000, 0],
  ['antimeridian_east_last_microdeg', 0, 179_999_999],
  ['antimeridian_west_first_microdeg', 0, -180_000_000],
  ['south_west_corner', -90_000_000, -180_000_000],
  ['north_east_corner', 89_999_999, 179_999_999],
];

const cells = CELL_FIXES.map(([id, latE6, lonE6]) => {
  const c = cellOf(latE6, lonE6);
  return { id, latE6, lonE6, expected: { latCell: c.latCell, lonCell: c.lonCell, cellId: c.cellId } };
});

// The half-open domain, as refusals rather than prose: the closed values are the same physical points as their
// negatives, so accepting them would put two cells at one place (and make the top cell's box impossible).
const OUT_OF_DOMAIN = [
  ['north_pole_is_excluded', 90_000_000, 0],
  ['antimeridian_east_is_excluded', 0, 180_000_000],
  ['south_pole_minus_one', -90_000_001, 0],
  ['antimeridian_west_minus_one', 0, -180_000_001],
  ['not_an_integer', 1.5, 0],
  ['not_a_number', Number.NaN, 0],
].map(([id, latE6, lonE6]) => {
  let error = null;
  try {
    cellOf(latE6, lonE6);
  } catch (e) {
    error = e.message;
  }
  if (!error) throw new Error(`out-of-domain ${id}: cellOf accepted a fix outside the domain`);
  return { id, latE6: Number.isFinite(latE6) ? latE6 : 'NaN', lonE6, error };
});

// The 50 m epsilon, spelled out: 449 µ° stays in the cell, 450 µ° moves to the next one, 1 µ° over an edge
// moves too. Recorded as a named assertion rather than an implied property of the fixtures above.
const EDGE_EPSILON = [
  ['stays_in_cell_449_microdeg', 0, 449, true],
  ['moves_at_450_microdeg', 0, 450, false],
  ['moves_one_microdeg_past_the_edge', 0, 451, false],
].map(([id, latA, lonB, sameCell]) => {
  const a = cellOf(latA, 0).cellId;
  const b = cellOf(latA, lonB).cellId;
  const actualSame = a === b;
  if (actualSame !== sameCell) throw new Error(`edge epsilon ${id}: sameCell ${actualSame}, expected ${sameCell}`);
  return { id, a: { latE6: latA, lonE6: 0, cellId: a }, b: { latE6: latA, lonE6: lonB, cellId: b }, sameCell };
});

// --- bboxes: the half-open claim is ASSERTED here, not left to a port to infer ----------------------
// The domain is half-open on its maximum, so a box's max corner is either the next cell's min corner or the
// excluded edge of the world (90.000000° / 180.000000°). Both are recorded, because "outside the box" and
// "outside the planet" look identical in a port that only checks `>` and are different bugs.
const EDGE_OF_WORLD = { latE6: 90_000_000, lonE6: 180_000_000 };
const BBOX_IDS = [
  ['origin_0_0', 'origin'],
  ['negative_both', 'negative_both'],
  ['venue_halo_real_center', 'venue_halo_real_center'],
  ['antimeridian_east_last_microdeg', 'antimeridian_east_last_microdeg'],
  ['south_west_corner', 'south_west_corner'],
  ['north_east_corner', 'north_east_corner'],
].map(([id, label]) => [label, cells.find((c) => c.id === id).expected.cellId]);

const bboxes = BBOX_IDS.map(([label, cellId]) => {
  const b = cellBbox(cellId);
  const atMin = cellOf(b.minLatE6, b.minLonE6).cellId === cellId;
  const edgeKind = (maxE6, limit, latOrLon) => {
    if (maxE6 === limit) return 'edge_of_world';
    const probe = latOrLon === 'lat' ? cellOf(maxE6, b.minLonE6) : cellOf(b.minLatE6, maxE6);
    if (probe.cellId === cellId) return 'overlap';
    if (probe.cellId !== cellId + (latOrLon === 'lat' ? GRID.lonSpan : 1)) return 'not_adjacent';
    return 'next_cell';
  };
  const latEdge = edgeKind(b.maxLatE6, EDGE_OF_WORLD.latE6, 'lat');
  const lonEdge = edgeKind(b.maxLonE6, EDGE_OF_WORLD.lonE6, 'lon');
  if (!atMin) throw new Error(`bbox ${cellId}: its own min corner is not in it`);
  if (latEdge === 'overlap' || lonEdge === 'overlap') throw new Error(`bbox ${cellId}: the box is not half-open`);
  if (latEdge === 'not_adjacent' || lonEdge === 'not_adjacent') {
    throw new Error(`bbox ${cellId}: the cell after this one is not the adjacent cell`);
  }
  // Every box must lie inside the domain: no fix the box claims may be one cellOf() rejects.
  if (b.minLatE6 < -90_000_000 || b.maxLatE6 > 90_000_000 || b.minLonE6 < -180_000_000 || b.maxLonE6 > 180_000_000) {
    throw new Error(`bbox ${cellId}: box leaves the domain`);
  }
  return {
    id: label,
    cellId,
    expected: {
      minLatE6: b.minLatE6,
      maxLatE6: b.maxLatE6,
      minLonE6: b.minLonE6,
      maxLonE6: b.maxLonE6,
      centerLat: b.centerLat,
      centerLon: b.centerLon,
      latEdge,
      lonEdge,
      halfOpen: true,
      minCornerInside: atMin,
    },
  };
});

// --- aggregation ------------------------------------------------------------------------------------
// Three fixes in the same cell, one cell apart: helpers build report sets around the Halo centre.
const CELL_LAT = 44_476_798;
const CELL_LON = 26_062_843;
const sameCell = (n) => ({ latE6: CELL_LAT + n, lonE6: CELL_LON + n });          // all inside one cell
const report = (install, level, pos, extra = {}) => ({
  latE6: pos.latE6,
  lonE6: pos.lonE6,
  level,
  installPubkey: install,
  windowEnd: NOW - 30,
  receivedAt: NOW - 29,
  peopleBucket: 2,
  ...extra,
});

const AGG_CASES = [
  ['one_reporter_emits_nothing', [report('inst-a', 4, sameCell(0))], { expect: 'insufficient' }],
  ['two_reporters_emit_nothing', [report('inst-a', 4, sameCell(0)), report('inst-b', 4, sameCell(3))], { expect: 'insufficient' }],
  ['three_distinct_reporters_ok', [
    report('inst-a', 3, sameCell(0)), report('inst-b', 3, sameCell(5)), report('inst-c', 4, sameCell(9)),
  ], { expect: 'ok' }],
  ['duplicate_installs_do_not_reach_the_floor', [
    report('inst-a', 4, sameCell(0)), report('inst-a', 4, sameCell(1)), report('inst-b', 4, sameCell(2)),
  ], { expect: 'insufficient' }],
  ['mad_rejects_one_outlier_of_four', [
    report('inst-a', 2, sameCell(0)), report('inst-b', 2, sameCell(4)), report('inst-c', 2, sameCell(8)),
    report('inst-d', 4, sameCell(12)),
  ], { expect: 'ok' }],
  ['mad_rejection_leaving_two_falls_short', [
    report('inst-a', 0, sameCell(0)), report('inst-b', 4, sameCell(4)), report('inst-c', 4, sameCell(8)),
  ], { expect: 'ok-or-insufficient' }],
  ['reports_split_across_two_cells', [
    report('inst-a', 3, sameCell(0)), report('inst-b', 3, sameCell(1)), report('inst-c', 3, sameCell(2)),
    report('inst-d', 4, { latE6: CELL_LAT + 900, lonE6: CELL_LON }), report('inst-e', 4, { latE6: CELL_LAT + 950, lonE6: CELL_LON }),
  ], { expect: 'mixed' }],
  ['fresh_organizer_beats_the_crowd_floor', [report('inst-a', 1, sameCell(0))], {
    expect: 'ok',
    organizer: { level: 4, updatedAt: NOW - 120 },
  }],
  ['stale_organizer_does_not', [report('inst-a', 1, sameCell(0))], {
    expect: 'insufficient',
    organizer: { level: 4, updatedAt: NOW - 4_000 },
  }],
  ['out_of_range_fix_is_dropped', [
    report('inst-a', 4, { latE6: 91_000_000, lonE6: CELL_LON }), report('inst-b', 4, sameCell(0)),
    report('inst-c', 4, sameCell(2)), report('inst-d', 4, sameCell(4)),
  ], { expect: 'ok' }],
];

const aggregation = AGG_CASES.map(([id, reports, opts]) => {
  const cellId = cellOf(CELL_LAT, CELL_LON).cellId;
  const organizer = opts.organizer ? [{ cellId, level: opts.organizer.level, updatedAt: opts.organizer.updatedAt }] : [];
  const out = aggregateCells(reports, { now: NOW, organizer });
  // Self-checks: 'insufficient' must carry no level at all (the privacy gate), and 'ok' must carry one.
  for (const c of out.cells) {
    if (c.status === 'insufficient' && c.level !== null) throw new Error(`${id}: insufficient cell carries a level`);
    if (c.status === 'ok' && !Number.isInteger(c.level)) throw new Error(`${id}: ok cell without a level`);
  }
  return { id, now: NOW, organizer, reports, expected: out.cells };
});

// --- lookup: the three states the UI needs ----------------------------------------------------------
// Built from GRID.minReporters rather than the literal 3: the point of the case is "exactly the floor publishes",
// which has to hold whatever the floor is. A hard-coded 3 here made the dependency probe fail as a crash instead
// of proving a dependency, and a fixture that cannot survive its own constant moving is a fixture that lies.
const lookupAggregation = aggregateCells(
  Array.from({ length: GRID.minReporters }, (_, i) => report(`inst-${i}`, 3, sameCell(i * 2))),
  { now: NOW, organizer: [] },
);
const lookup = [
  ['cell_with_exactly_the_floor_of_reporters', cellOf(CELL_LAT, CELL_LON).cellId, 'ok'],
  ['cell_with_nobody', cellOf(0, 0).cellId, 'no_data'],
].map(([id, cellId, expect]) => {
  const got = lookupCell(lookupAggregation, cellId);
  if (got.status !== expect) throw new Error(`lookup ${id}: ${got.status}, expected ${expect}`);
  return { id, cellId, expected: got, aggregation: lookupAggregation };
});

const insufficientAggregation = aggregateCells([report('inst-a', 3, sameCell(0))], { now: NOW, organizer: [] });
const lookupInsufficient = {
  id: 'cell_with_one_reporter_says_insufficient',
  cellId: cellOf(CELL_LAT, CELL_LON).cellId,
  expected: lookupCell(insufficientAggregation, cellOf(CELL_LAT, CELL_LON).cellId),
  aggregation: insufficientAggregation,
};

// --- payloads ---------------------------------------------------------------------------------------
const cellA = cellOf(CELL_LAT, CELL_LON).cellId;
const cellB = cellOf(CELL_LAT + 450, CELL_LON).cellId;
const cellC = cellOf(CELL_LAT, CELL_LON + 900).cellId;

const payloadCases = [
  ['one_cell', { cells: [{ cellId: cellA, level: 3, reporterBucket: 2 }], keyId: 1, snapshotAt: NOW }],
  // Sorted by cell id, not by how the cells were constructed: the layout REQUIRES ascending ids, and building
  // the list in "row then column" order was silently descending until the encoder rejected it. Kept as a
  // named case so the requirement is visible in the vectors rather than only inside the encoder.
  ['three_cells_ascending', {
    cells: [
      { cellId: cellA, level: 4, reporterBucket: 5 },
      { cellId: cellB, level: 0, reporterBucket: 0 },
      { cellId: cellC, level: 1, reporterBucket: 7 },
    ]
      .slice()
      .sort((x, y) => x.cellId - y.cellId),
    keyId: 8,
    snapshotAt: NOW + 1,
  }],
  ['varied_cell_ids_negative_side', {
    cells: [
      { cellId: cellOf(-1, -1).cellId, level: 1, reporterBucket: 1 },
      { cellId: cellOf(0, 0).cellId, level: 2, reporterBucket: 3 },
    ],
    keyId: 2,
    snapshotAt: NOW,
  }],
].map(([id, input]) => {
  const bytes = encodeGridPayload(input);
  const back = decodeGridPayload(bytes);
  if (!back.ok) throw new Error(`payload ${id}: does not decode (${back.reason})`);
  if (back.cells.length !== input.cells.length) throw new Error(`payload ${id}: cell count`);
  return {
    id,
    input: { keyId: input.keyId, snapshotAt: input.snapshotAt, cells: input.cells },
    expected: { hex: hex(bytes), byteLength: bytes.length, decoded: { keyId: back.keyId, snapshotAt: back.snapshotAt, cells: back.cells } },
  };
});

// One named rejection per malformed field: each case is built by mutating a valid payload.
const base = encodeGridPayload({
  cells: [{ cellId: cellA, level: 3, reporterBucket: 2 }, { cellId: cellB, level: 2, reporterBucket: 1 }],
  keyId: 1,
  snapshotAt: NOW,
});
// mutate() honours a REPLACEMENT buffer as well as an in-place edit: the truncation case returned a shorter
// array from its callback and the return value was being discarded, so that "reject" case was silently
// asserting against an intact payload and could never fail. (Found by the case failing, not by review.)
const mutate = (fn) => {
  const copy = Uint8Array.from(base);
  const replaced = fn(copy);
  return hex(replaced instanceof Uint8Array ? replaced : copy);
};

const payloadRejects = [
  ['key_id_zero', mutate((b) => { b[0] = 0; }), 'key_id_zero'],
  ['key_id_out_of_range', mutate((b) => { b[0] = 9; }), 'key_id_range'],
  ['wrong_kind', mutate((b) => { b[1] = 0x07; }), 'wrong_kind'],
  ['v1_frame_is_rejected_by_a_v2_reader', mutate((b) => { b[2] = 0x01; }), 'wrong_version'],
  ['cell_count_zero', mutate((b) => { b[7] = 0; }), 'cell_count_range'],
  ['cell_count_too_many', mutate((b) => { b[7] = GRID.maxCellsPerPayload + 1; }), 'cell_count_range'],
  ['payload_len_mismatch', mutate((b) => b.slice(0, b.length - 1)), 'payload_len_mismatch'],
  ['reserved_bit_set', mutate((b) => { b[GRID.payloadHeaderLen] |= 0x80; }), 'reserved_bit_set'],
  ['bad_level_0x05', mutate((b) => { b[GRID.payloadHeaderLen + 5] = (0x05 << 4) | 0x02; }), 'bad_level'],
  ['bad_reporter_bucket', mutate((b) => { b[GRID.payloadHeaderLen + 5] = (0x03 << 4) | 0x08; }), 'bad_reporter_bucket'],
  ['cells_not_ascending', mutate((b) => {
    // swap the two cell records so the ids descend
    const at = GRID.payloadHeaderLen;
    const first = b.slice(at, at + GRID.cellRecordLen);
    b.copyWithin(at, at + GRID.cellRecordLen, at + 2 * GRID.cellRecordLen);
    b.set(first, at + GRID.cellRecordLen);
  }), 'cells_not_ascending'],
  ['too_short', hex(base.slice(0, GRID.payloadHeaderLen - 1)), 'too_short'],
].map(([id, payloadHex, reason]) => {
  const got = decodeGridPayload(Uint8Array.from(Buffer.from(payloadHex, 'hex')));
  if (got.ok) throw new Error(`reject ${id}: decoded successfully, expected ${reason}`);
  if (got.reason !== reason) throw new Error(`reject ${id}: ${got.reason}, expected ${reason}`);
  return { id, payloadHex, expected: { ok: false, reason } };
});

// One named refusal per way a caller could smuggle something onto the wire. The first two are the privacy ones:
// a sub-floor cell has level null, and 0x0f is the reader's no-level sentinel, so neither may ever be written.
const encodeRejects = [
  ['level_null_sub_floor_cell', { cells: [{ cellId: cellA, level: null, reporterBucket: 0 }], keyId: 1, snapshotAt: NOW }],
  ['level_is_the_readers_no_level_sentinel', { cells: [{ cellId: cellA, level: 0x0f, reporterBucket: 0 }], keyId: 1, snapshotAt: NOW }],
  ['reporter_bucket_out_of_range', { cells: [{ cellId: cellA, level: 2, reporterBucket: GRID.reporterBuckets.length }], keyId: 1, snapshotAt: NOW }],
  ['cells_descending', { cells: [{ cellId: cellB, level: 2, reporterBucket: 0 }, { cellId: cellA, level: 2, reporterBucket: 0 }], keyId: 1, snapshotAt: NOW }],
  ['cells_duplicated', { cells: [{ cellId: cellA, level: 2, reporterBucket: 0 }, { cellId: cellA, level: 3, reporterBucket: 0 }], keyId: 1, snapshotAt: NOW }],
  ['no_cells_at_all', { cells: [], keyId: 1, snapshotAt: NOW }],
  ['key_id_out_of_range', { cells: [{ cellId: cellA, level: 2, reporterBucket: 0 }], keyId: 9, snapshotAt: NOW }],
  ['snapshot_at_not_u32', { cells: [{ cellId: cellA, level: 2, reporterBucket: 0 }], keyId: 1, snapshotAt: -1 }],
].map(([id, input]) => {
  let error = null;
  try {
    encodeGridPayload(input);
  } catch (e) {
    error = e.message;
  }
  if (!error) throw new Error(`encodeReject ${id}: the encoder accepted input it must refuse`);
  return { id, input: { keyId: input.keyId, snapshotAt: input.snapshotAt, cells: input.cells }, error };
});

const doc = {
  spec: 'docs/spec/HEAT-GRID.md (task 488d678a: heatmap leaves the 32 Nibiru zones, global ~50 m cells)',
  generator: 'node core/heatmap/gen_heatgrid.mjs',
  schema: 'linkup-heat-grid-vectors-v1',
  float_tolerance: 1e-6,
  constants: GRID,
  cellSize: { at_0_deg: cellSizeMetersAt(0), at_44_5_deg: cellSizeMetersAt(44.5) },
  cells,
  outOfDomain: OUT_OF_DOMAIN,
  edgeEpsilon: EDGE_EPSILON,
  bboxes,
  aggregation,
  lookup: [...lookup, lookupInsufficient],
  payloads: payloadCases,
  payloadRejects,
  encodeRejects,
};

const text = JSON.stringify(doc, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) {
    console.error('heatgrid_vectors.json drift: run node core/heatmap/gen_heatgrid.mjs');
    process.exit(1);
  }
  console.log('heatgrid_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)}`);
}
