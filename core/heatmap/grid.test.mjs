/**
 * HEAT-GRID v2 test suite (task 488d678a, SPEC_CHANGE per human lead via alex).
 *
 * Order matters: the PRIVACY section comes first, because a green grid that leaks is worse than a red one.
 * Everything after it replays core/heatmap/traces/heatgrid_vectors.json (generated, never hand-edited) and then
 * asserts the invariants the spec claims.
 *
 * Run: node --test core/heatmap/grid.test.mjs
 */

import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  GRID,
  aggregateCells,
  cellBbox,
  cellIdOf,
  cellOf,
  cellSizeMetersAt,
  decodeGridPayload,
  encodeGridPayload,
  lookupCell,
  packCell,
  unpackCell,
} from './grid.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const VECTORS_PATH = path.join(__dirname, 'traces/heatgrid_vectors.json');
const vectors = JSON.parse(fs.readFileSync(VECTORS_PATH, 'utf8'));

const HALO = { latE6: 44_476_798, lonE6: 26_062_843 };
const NOW = 1_797_126_000;

// A report at a coordinate, from a named install. Levels are 0..15 in v1 units.
const report = (id, latE6, lonE6, level, extra = {}) => ({
  latE6,
  lonE6,
  level,
  installPubkey: `inst-${id}`,
  windowEnd: NOW - 30,
  receivedAt: NOW - 29,
  ...extra,
});

const hexOf = (bytes) => Buffer.from(bytes).toString('hex');
const MAX_LEVEL = 4; // v1 levels are 0..4 (HEAT_CONSTANTS.maxLevel); the frame is 4 bits wide but 0x0f is a sentinel

const okCellsOf = (reports, opts = {}) =>
  aggregateCells(reports, { now: NOW, ...opts }).cells.filter((c) => c.status === 'ok');

// =====================================================================================================
// PRIVACY (regression tests first, per the task's hard constraint)
// =====================================================================================================

test('privacy: fewer than 3 distinct reporters emits NO level at all', () => {
  // Invariant over every count below the floor, not just the three vector cases: a cell may never carry a level
  // when fewer than 3 distinct installs back it.
  for (const n of [0, 1, 2]) {
    const reports = [];
    for (let i = 0; i < n; i += 1) reports.push(report(i, HALO.latE6 + i, HALO.lonE6, 4 + i));
    const { cells } = aggregateCells(reports, { now: NOW });
    if (n === 0) {
      assert.equal(cells.length, 0, 'no reports means no cell entry, not a zero cell');
      continue;
    }
    assert.equal(cells.length, 1);
    assert.notEqual(cells[0].status, 'ok', `${n} reporters must not be ok`);
    assert.equal(cells[0].level, null, `${n} reporters must not carry a level`);
    assert.equal(cells[0].reporterBucket, null, `${n} reporters must not carry a reporter bucket`);
    assert.equal(cells[0].reporters, n, 'the count itself is reported, so the UI can say "not enough yet"');
  }
});

test('privacy: the floor is 3 DISTINCT installs, not 3 reports', () => {
  // The control that keeps the previous test from merely restating a constant: the same code path DOES emit at 3.
  const three = okCellsOf([report('a', HALO.latE6, HALO.lonE6, 4), report('b', HALO.latE6 + 100, HALO.lonE6, 4), report('c', HALO.latE6, HALO.lonE6 + 100, 4)]);
  assert.equal(three.length, 1, 'three distinct installs must emit');
  assert.equal(three[0].level, 4);
  assert.equal(three[0].reporters, 3);

  // ...and three reports from ONE install do not, even though the raw report count is 3.
  const oneInstallThreeTimes = aggregateCells(
    [
      report('a', HALO.latE6, HALO.lonE6, 4),
      report('a', HALO.latE6 + 10, HALO.lonE6 + 10, 15, { windowEnd: NOW - 20, receivedAt: NOW - 19 }),
      report('a', HALO.latE6 + 20, HALO.lonE6 + 20, 15, { windowEnd: NOW - 10, receivedAt: NOW - 9 }),
    ],
    { now: NOW },
  );
  assert.equal(oneInstallThreeTimes.cells.length, 1);
  assert.equal(oneInstallThreeTimes.cells[0].status, 'insufficient');
  assert.equal(oneInstallThreeTimes.cells[0].level, null);
  assert.equal(oneInstallThreeTimes.cells[0].reporters, 1, 'one install is one vote, however often it repeats');
});

test('privacy: an insufficient cell can never be encoded into a frame', () => {
  // Belt and braces for the floor: the encoder refuses level null, so a caller that ignored `status` cannot
  // smuggle a sub-floor cell onto the wire.
  const ins = aggregateCells([report('a', HALO.latE6, HALO.lonE6, 4), report('b', HALO.latE6, HALO.lonE6, 5)], { now: NOW });
  assert.equal(ins.cells[0].status, 'insufficient');
  assert.throws(
    () => encodeGridPayload({ cells: [{ cellId: ins.cells[0].cellId, level: ins.cells[0].level, reporterBucket: 0 }] }),
    /level/,
  );
});

test('privacy: the payload carries no coordinates and no reporter identity', () => {
  // All three fixes must sit inside ONE cell, so the 300 microdegree offset is measured from the cell origin
  // rather than from HALO: the point of the test is what one cell leaks, not where the cell boundary is.
  const lonBase = Math.floor(HALO.lonE6 / GRID.microDegPerCell) * GRID.microDegPerCell;
  const reports = [
    report('alpha', HALO.latE6, lonBase, 3),
    report('bravo', HALO.latE6 + 120, lonBase + 90, 3),
    report('charlie', HALO.latE6 + 40, lonBase + 300, 3),
  ];
  const ok = okCellsOf(reports);
  assert.equal(ok.length, 1, 'the three reporters must land in a single cell for this test to mean anything');
  assert.equal(ok[0].reporters, 3);
  const bytes = encodeGridPayload({
    cells: ok.map((c) => ({ cellId: c.cellId, level: c.level, reporterBucket: c.reporterBucket })),
    keyId: 1,
    snapshotAt: NOW,
  });
  const haystack = hexOf(bytes);

  // 1. No coordinate survives: not the exact microdegree fix, not the victim's install name, not the report
  //    timestamps, not the people bucket (a per-reporter attribute is the easiest way to re-identify a crowd).
  for (const r of reports) {
    for (const value of [r.latE6, r.lonE6, r.windowEnd, r.receivedAt]) {
      const be8 = Buffer.alloc(8);
      be8.writeBigInt64BE(BigInt(value));
      assert.ok(!haystack.includes(be8.toString('hex')), `payload must not contain ${value}`);
      const be4 = Buffer.alloc(4);
      be4.writeInt32BE(value);
      assert.ok(!haystack.includes(be4.toString('hex')), `payload must not contain ${value} as 4 bytes`);
    }
    assert.ok(!bytes.toString('latin1').includes(r.installPubkey), 'no install identity on the wire');
  }

  // 2. The decoded shape is closed: adding a field is a spec change, not a refactor.
  const back = decodeGridPayload(bytes);
  assert.ok(back.ok);
  assert.deepEqual(Object.keys(back).sort(), ['cells', 'keyId', 'ok', 'snapshotAt']);
  for (const c of back.cells) assert.deepEqual(Object.keys(c).sort(), ['cellId', 'level', 'reporterBucket']);
});

test('privacy: reporter count leaks only as a bucket, and size does not depend on the crowd', () => {
  // Two facts that have to hold together: the frame length is a function of the cell count alone (so frame size
  // is not a side channel on how many people reported), and the count is coarsened to a bucket.
  const cell = { cellId: cellIdOf(HALO.latE6, HALO.lonE6), level: 2 };
  const sizes = [];
  for (const bucket of [0, 1, 3, 7]) {
    const bytes = encodeGridPayload({ cells: [{ ...cell, reporterBucket: bucket }], keyId: 1, snapshotAt: NOW });
    sizes.push(bytes.length);
    const back = decodeGridPayload(bytes);
    assert.equal(back.cells[0].reporterBucket, bucket);
  }
  assert.deepEqual(
    sizes,
    sizes.map(() => GRID.payloadHeaderLen + GRID.cellRecordLen),
    'frame size must not vary with the crowd',
  );
});

test('privacy: the payload distinguishes "nobody" from "not enough yet" from "a real zero"', () => {
  // The UI has to print three different things. If `insufficient` collapsed into level 0 the map would draw a
  // confident zero over an empty field; if `no_data` collapsed into insufficient it would ask people to wait for
  // reports that will never arrive in a cell nobody is in.
  const empty = aggregateCells([], { now: NOW });
  assert.deepEqual(empty.cells, [], 'no reports at all: no cells');
  assert.equal(lookupCell(empty, cellIdOf(HALO.latE6, HALO.lonE6)).status, 'no_data');

  const thin = aggregateCells([report('a', HALO.latE6, HALO.lonE6, 9)], { now: NOW });
  const looked = lookupCell(thin, cellIdOf(HALO.latE6, HALO.lonE6));
  assert.equal(looked.status, 'insufficient');
  assert.equal(looked.level, null);

  // A genuine zero level from enough reporters stays a zero and is encodable: 0 is data, not absence.
  const zero = aggregateCells([report('a', HALO.latE6, HALO.lonE6, 0), report('b', HALO.latE6 + 60, HALO.lonE6, 0), report('c', HALO.latE6, HALO.lonE6 + 60, 0)], { now: NOW });
  assert.equal(zero.cells[0].status, 'ok');
  assert.equal(zero.cells[0].level, 0);
  const bytes = encodeGridPayload({ cells: [{ cellId: zero.cells[0].cellId, level: 0, reporterBucket: zero.cells[0].reporterBucket }] });
  assert.ok(decodeGridPayload(bytes).ok, 'a real zero must survive the wire');
});

test('privacy: the cell is the ONLY location information, and it is 50 m coarse', () => {
  // Coordinate-recovery test: two crowds in the same cell are indistinguishable on the wire, and the finest
  // resolution any reader can recover is the cell box.
  const here = encodeGridPayload({ cells: [{ cellId: cellIdOf(HALO.latE6, HALO.lonE6), level: 3, reporterBucket: 2 }], keyId: 1, snapshotAt: NOW });
  const nearEdge = encodeGridPayload({ cells: [{ cellId: cellIdOf(HALO.latE6 + 100, HALO.lonE6 + 100), level: 3, reporterBucket: 2 }], keyId: 1, snapshotAt: NOW });
  assert.notEqual(cellIdOf(HALO.latE6 + 100, HALO.lonE6 + 100), 0);
  assert.equal(hexOf(here), hexOf(nearEdge), 'reports inside one cell must be indistinguishable');
  // ...and crossing the 450 microdegree edge IS visible, which is the point of the cell being the resolution.
  const acrossEdge = encodeGridPayload({ cells: [{ cellId: cellIdOf(HALO.latE6 + 450, HALO.lonE6), level: 3, reporterBucket: 2 }], keyId: 1, snapshotAt: NOW });
  assert.notEqual(hexOf(here), hexOf(acrossEdge), 'a different cell must produce a different frame');

  const box = cellBbox(cellIdOf(HALO.latE6, HALO.lonE6));
  const size = cellSizeMetersAt(HALO.latE6 / 1e6);
  assert.ok(box.maxLatE6 - box.minLatE6 === GRID.microDegPerCell);
  // At 44.5 deg the cell is ~50 m tall and ~36 m wide: the promised "roughly 50 m" is a floor, not an overshoot.
  assert.ok(size.latM > 49 && size.latM < 51, `lat cell size ${size.latM}`);
  assert.ok(size.lonM > 35 && size.lonM < 36, `lon cell size ${size.lonM}`);
});

// =====================================================================================================
// VECTOR REPLAY (the file the generator writes is the contract)
// =====================================================================================================

test('vectors: constants are frozen and match the module', () => {
  assert.deepEqual(vectors.constants, JSON.parse(JSON.stringify(GRID)));
  assert.ok(Object.isFrozen(GRID));
});

test('vectors: cellOf / cellIdOf / packCell / unpackCell', () => {
  assert.equal(vectors.cells.length, 20);
  for (const v of vectors.cells) {
    const got = cellOf(v.latE6, v.lonE6);
    assert.deepEqual(got, v.expected, `cell ${v.id}`);
    assert.equal(cellIdOf(v.latE6, v.lonE6), v.expected.cellId, `cell id ${v.id}`);
    assert.deepEqual(unpackCell(v.expected.cellId), { latCell: v.expected.latCell, lonCell: v.expected.lonCell });
    assert.equal(packCell(v.expected.latCell, v.expected.lonCell), v.expected.cellId, `pack ${v.id}`);
  }
});

test('vectors: the half-open domain refuses every closed-end value', () => {
  // +90e6 / +180e6 are the same physical point as -90e6 / -180e6. Accepting both ends would give one place two
  // cells and make the top cell's box end at a coordinate that cannot exist.
  assert.equal(vectors.outOfDomain.length, 6);
  for (const v of vectors.outOfDomain) {
    assert.throws(() => cellOf(v.latE6 === 'NaN' ? Number.NaN : v.latE6, v.lonE6), (e) => {
      assert.equal(e.message, v.error, `out-of-domain ${v.id}`);
      return true;
    }, `cellOf accepted ${v.id}`);
  }
  // and the last legal fix one micro-degree below each limit is the corner cell
  const ne = cellOf(89_999_999, 179_999_999);
  assert.deepEqual(ne, { latCell: GRID.latCellMax, lonCell: GRID.lonCellMax, cellId: packCell(GRID.latCellMax, GRID.lonCellMax) });
});

test('vectors: the 50 m edge (450 microdegrees) and its epsilon', () => {
  assert.equal(vectors.edgeEpsilon.length, 3);
  for (const v of vectors.edgeEpsilon) {
    const same = cellOf(v.a.latE6, v.a.lonE6).cellId === cellOf(v.b.latE6, v.b.lonE6).cellId;
    assert.equal(cellOf(v.a.latE6, v.a.lonE6).cellId, v.a.cellId, `a ${v.id}`);
    assert.equal(cellOf(v.b.latE6, v.b.lonE6).cellId, v.b.cellId, `b ${v.id}`);
    assert.equal(same, v.sameCell, `sameCell ${v.id}`);
  }
});

test('vectors: bboxes are half-open, and their max edge is either the next cell or the world', () => {
  assert.equal(vectors.bboxes.length, 6);
  for (const v of vectors.bboxes) {
    const box = cellBbox(v.cellId);
    const { latEdge, lonEdge, halfOpen, minCornerInside } = v.expected;
    assert.deepEqual(box, {
      latCell: box.latCell,
      lonCell: box.lonCell,
      minLatE6: v.expected.minLatE6,
      maxLatE6: v.expected.maxLatE6,
      minLonE6: v.expected.minLonE6,
      maxLonE6: v.expected.maxLonE6,
      centerLat: v.expected.centerLat,
      centerLon: v.expected.centerLon,
    }, `bbox ${v.cellId}`);
    // The record's own claims about that box, checked against the module rather than copied.
    assert.equal(halfOpen, true, `halfOpen ${v.id}`);
    assert.equal(minCornerInside, cellOf(box.minLatE6, box.minLonE6).cellId === v.cellId, `minCornerInside ${v.id}`);
    assert.notEqual(latEdge, 'overlap', `latEdge ${v.id}`);
    assert.notEqual(lonEdge, 'overlap', `lonEdge ${v.id}`);
    assert.equal(
      latEdge === 'edge_of_world' ? box.maxLatE6 === 90_000_000 : cellOf(box.maxLatE6, box.minLonE6).cellId !== v.cellId,
      true,
      `latEdge kind ${v.id}`,
    );
    assert.equal(
      lonEdge === 'edge_of_world' ? box.maxLonE6 === 180_000_000 : cellOf(box.minLatE6, box.maxLonE6).cellId !== v.cellId,
      true,
      `lonEdge kind ${v.id}`,
    );
  }
});

test('vectors: cell size in metres', () => {
  for (const [name, expected] of Object.entries(vectors.cellSize)) {
    const m = /^at_(\d+)(?:_(\d+))?_deg$/.exec(name);
    assert.ok(m, `unparsed cellSize key ${name}`);
    const latDeg = Number(m[2] === undefined ? m[1] : `${m[1]}.${m[2]}`);
    const got = cellSizeMetersAt(latDeg);
    assert.equal(got.latM, expected.latM, `latM ${name}`);
    assert.equal(got.lonM, expected.lonM, `lonM ${name}`);
  }
});

test('vectors: aggregation, MAD rejection and organizer override', () => {
  assert.equal(vectors.aggregation.length, 10);
  for (const v of vectors.aggregation) {
    const got = aggregateCells(v.reports, { now: v.now, organizer: v.organizer });
    assert.deepEqual(got.cells, v.expected, `aggregation ${v.id}`);
  }
});

test('vectors: lookupCell statuses', () => {
  assert.equal(vectors.lookup.length, 3);
  for (const v of vectors.lookup) {
    assert.deepEqual(lookupCell(v.aggregation, v.cellId), v.expected, `lookup ${v.id}`);
  }
});

test('vectors: payload bytes round-trip', () => {
  assert.equal(vectors.payloads.length, 3);
  for (const v of vectors.payloads) {
    const bytes = encodeGridPayload(v.input);
    assert.equal(bytes.length, v.expected.byteLength, `length ${v.id}`);
    assert.equal(hexOf(bytes), v.expected.hex, `hex ${v.id}`);
    const back = decodeGridPayload(Buffer.from(v.expected.hex, 'hex'));
    assert.ok(back.ok, `decode ${v.id}`);
    assert.deepEqual(back, { ok: true, ...v.expected.decoded }, `round-trip ${v.id}`);
  }
});

test('vectors: every malformed payload is rejected for its named reason', () => {
  assert.equal(vectors.payloadRejects.length, 12);
  for (const v of vectors.payloadRejects) {
    const got = decodeGridPayload(Buffer.from(v.payloadHex, 'hex'));
    assert.equal(got.ok, false, `reject ${v.id} decoded`);
    assert.equal(got.reason, v.expected.reason, `reject ${v.id}`);
  }
});

test('vectors: the encoder refuses every way to put a sub-floor or sentinel cell on the wire', () => {
  assert.equal(vectors.encodeRejects.length, 8);
  for (const v of vectors.encodeRejects) {
    assert.throws(() => encodeGridPayload(v.input), (e) => {
      assert.equal(e.message, v.error, `encode reject ${v.id}`);
      return true;
    }, `encode reject ${v.id} was accepted`);
  }
});

// =====================================================================================================
// INVARIANTS
// =====================================================================================================

test('invariant: every in-domain coordinate belongs to exactly one cell', () => {
  // No coordinate may land in zero cells or two cells. Walked across the 450 microdegree boundary and across the
  // domain edges, because that is where a floor()/round() mistake hides.
  const probes = [];
  for (const base of [-179_999_550, -450, 0, 450, 44_476_650, 89_999_550, 180_000_000 - 450]) {
    for (let d = -2; d <= 2; d += 1) probes.push(base + d);
  }
  for (const lonE6 of probes) {
    for (const latE6 of [-90_000_000, -44_476_500, 0, 44_476_500, 89_999_999]) {
      const { cellId } = cellOf(latE6, lonE6);
      const box = cellBbox(cellId);
      assert.ok(
        latE6 >= box.minLatE6 && latE6 < box.maxLatE6 && lonE6 >= box.minLonE6 && lonE6 < box.maxLonE6,
        `(${latE6},${lonE6}) is not inside its own bbox ${JSON.stringify(box)}`,
      );
    }
  }
});

test('invariant: cell ids sort in the same order as (latCell, lonCell)', () => {
  const unpackCellOf = ([latCell, lonCell]) => ({ latCell, lonCell, cellId: packCell(latCell, lonCell) });
  const samples = [
    [0, 0], [0, 1], [1, 0], [1, 1], [-1, 0], [0, -1], [-1, -1],
    [GRID.latCellMax, GRID.lonCellMax], [GRID.latCellMin, GRID.lonCellMin],
    [cellOf(89_999_000, 179_999_000).latCell, cellOf(89_999_000, 179_999_000).lonCell],
  ];
  for (let i = 0; i < samples.length; i += 1) {
    for (let j = 0; j < samples.length; j += 1) {
      const a = unpackCellOf(samples[i]);
      const b = unpackCellOf(samples[j]);
      const lex = a.latCell - b.latCell || a.lonCell - b.lonCell;
      assert.equal(Math.sign(a.cellId - b.cellId), Math.sign(lex), `${samples[i]} vs ${samples[j]}`);
    }
  }
});

test('invariant: aggregation is order-independent and does not mutate its input', () => {
  const reports = Object.freeze([
    Object.freeze(report('a', HALO.latE6, HALO.lonE6, 4)),
    Object.freeze(report('b', HALO.latE6 + 100, HALO.lonE6, 5)),
    Object.freeze(report('c', HALO.latE6, HALO.lonE6 + 100, 6)),
    Object.freeze(report('d', HALO.latE6 + 200, HALO.lonE6 + 200, 7)),
  ]);
  const forward = aggregateCells(reports, { now: NOW });
  const reversed = aggregateCells([...reports].reverse(), { now: NOW });
  assert.deepEqual(forward, reversed, 'a shuffled uplink order must not change the answer');
});

test('invariant: a latched report does not re-vote when the same install re-sends an older window', () => {
  const base = [report('a', HALO.latE6, HALO.lonE6, 4), report('b', HALO.latE6, HALO.lonE6, 4), report('c', HALO.latE6, HALO.lonE6, 4)];
  const replay = aggregateCells([...base, report('a', HALO.latE6, HALO.lonE6, 15, { windowEnd: NOW - 90, receivedAt: NOW - 5 })], { now: NOW });
  assert.equal(replay.cells[0].reporters, 3);
  assert.equal(replay.cells[0].level, 4, 'a late duplicate must not outvote the install\'s newer window');
});

test('invariant: out-of-range fixes are dropped, never mapped to a made-up cell', () => {
  const { cells } = aggregateCells([report('a', 90_000_001, 0, 4), report('b', 0, 180_000_001, 4), report('c', 0, 0, 4)], { now: NOW });
  assert.equal(cells.length, 1, 'only the in-range fix forms a cell');
  assert.equal(cells[0].cellId, cellIdOf(0, 0));
});

test('invariant: payloads round-trip for every cell count up to the cap, and refuse one more', () => {
  const cells = [];
  for (let i = 0; i < GRID.maxCellsPerPayload; i += 1) {
    cells.push({
      cellId: cellIdOf(44_400_000 + i * 1000, 26_000_000 + i * 700),
      level: i % (MAX_LEVEL + 1),
      reporterBucket: i % GRID.reporterBuckets.length,
    });
  }
  for (let n = 1; n <= GRID.maxCellsPerPayload; n += 1) {
    const slice = cells.slice(0, n).sort((a, b) => a.cellId - b.cellId);
    const bytes = encodeGridPayload({ cells: slice, keyId: 3, snapshotAt: NOW });
    assert.equal(bytes.length, GRID.payloadHeaderLen + GRID.cellRecordLen * n);
    const back = decodeGridPayload(bytes);
    assert.ok(back.ok, `n=${n}`);
    assert.deepEqual(back.cells, slice, `n=${n}`);
  }
  const tooMany = cells.concat([{ cellId: cellIdOf(0, 0), level: 1, reporterBucket: 0 }]).sort((a, b) => a.cellId - b.cellId);
  assert.throws(() => encodeGridPayload({ cells: tooMany }), /cells/, 'the cap is enforced, not truncated');
});

test('invariant: a v1 frame is not silently readable as v2', () => {
  // The version field exists so the two layouts can co-exist during rollout. A v2 reader must say "wrong
  // version" rather than reinterpret v1 bytes as cells.
  const v2 = encodeGridPayload({ cells: [{ cellId: cellIdOf(0, 0), level: 3, reporterBucket: 1 }], keyId: 1, snapshotAt: NOW });
  const asV1 = Buffer.from(v2);
  asV1[2] = 1;
  assert.deepEqual(decodeGridPayload(asV1), { ok: false, reason: 'wrong_version' });
});

test('invariant: aggregateCells rejects a non-array and tolerates junk entries', () => {
  assert.throws(() => aggregateCells(null), /array/);
  const { cells } = aggregateCells([null, {}, { latE6: 0, lonE6: 0 }, report('a', 0, 0, 3)], { now: NOW });
  assert.equal(cells.length, 1, 'junk entries are skipped, a level-less fix never forms a cell');
  assert.equal(cells[0].reporters, 1);
});
