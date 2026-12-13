/**
 * HEAT-GRID v2 (task 488d678a, human lead's decision via alex): the heatmap leaves the 32 fixed Nibiru zones
 * and becomes a global grid of ~50 m cells, so "how busy is it here" works at every venue the app is used at.
 *
 * Privacy rules are UNCHANGED and non-negotiable (opt-in only, no coordinates in identifiable form, minimum 3
 * distinct reporters per cell, MAD outlier rejection, organizer override). What changes is only the spatial unit
 * — and that is a real change to how much the server learns, so it is spelled out in docs/spec/HEAT-GRID.md
 * §7 "privacy delta" rather than assumed away. The gate itself lives here: `aggregateCells` will not produce a
 * level for a cell with fewer than `minReporters` DISTINCT installs, and the payload carries no coordinates and
 * no reporter identity (a cell id is a ~50 m bucket, by design, and nothing smaller).
 *
 * THE CELL ID. Cell ids are pure integer arithmetic on the wire's own micro-degree integers — no projection,
 * no `log`/`tan`/trigonometry anywhere — so every platform produces bit-identical ids. A Mercator or metre-grid
 * scheme would need `Math.log(Math.tan(...))`, and one ulp of difference between libms puts the same fix in
 * different cells on iOS and Android: that is precisely the "50 m edge fails in the field" bug this avoids.
 *
 *   cellLat = floor(latE6 / 450)          // 450 µ° ≈ 50.1 m of latitude, exactly representable
 *   cellLon = floor(lonE6 / 450)          // ≈ 50.1 m × cos(lat) of longitude
 *   cellId  = (cellLat + 200_000) * 800_001 + (cellLon + 400_000)
 *
 * Ranges: cellLat ∈ [-200000, 200000], cellLon ∈ [-400000, 400000] → id ≤ ~3.2e11, far inside 2^53, so a JS
 * number, a Swift Double, a Kotlin Double and a u64 all hold it exactly. Cells are HALF-OPEN in degrees
 * `[min, max)`: a fix exactly on a shared edge belongs to the cell to its north/east, always, on every platform.
 *
 * v1 (`heatmap.mjs`, 32 zones, 4-bit packed levels) is untouched: this module imports from it rather than
 * editing it, so `heatmap_vectors.json` stays byte-identical (proved by `gen_heatmap.mjs --check`).
 */

import { HEAT_CONSTANTS, aggregateReporterRecords } from './heatmap.mjs';

export const GRID = Object.freeze({
  /** v2 payload version byte. v1 frames keep 0x01 and are unaffected. */
  payloadVersion: 2,
  /** Cell edge in micro-degrees: 450 µ° = 0.00045° ≈ 50.09 m of latitude. */
  microDegPerCell: 450,
  /**
   * The DOMAIN is half-open: valid fixes are latE6 in [-90e6, +90e6) and lonE6 in [-180e6, +180e6), because
   * +90/+180 are the same physical point as their negatives. With an inclusive maximum the extreme cell's box
   * ends at a coordinate that cannot exist (and would have to be clipped), or a cell exists that no fix can be
   * in — so the last cell index is one short: latCell 199_999 reaches 90.000000°, lonCell 399_999 reaches
   * 180.000000°, both exclusive. (Found by the generator: the antimeridian cell's max corner was 180.000450°.)
   */
  latCellMin: -200_000,
  latCellMax: 199_999,
  lonCellMin: -400_000,
  lonCellMax: 399_999,
  /** Packing radix: exactly the number of longitude cells (800_000), so ids are dense and order-stable. */
  lonSpan: 800_000,
  /** Bumped if the packing ever changes; carried in the exported doc, never on the wire. */
  cellIdScheme: 1,
  /** Privacy floor, shared with v1 so there is one number, not two. */
  minReporters: HEAT_CONSTANTS.minReporters,
  /** v1's evaluation window and organizer freshness, reused verbatim. */
  windowSec: HEAT_CONSTANTS.windowSec,
  organizerFreshSec: HEAT_CONSTANTS.organizerFreshSec,
  organizerFutureSkewSec: HEAT_CONSTANTS.maxClockSkewSec,
  /** Payload: 8 bytes of header + 6 bytes per cell; at most 16 cells per frame. */
  maxCellsPerPayload: 16,
  payloadHeaderLen: 8,
  cellRecordLen: 6,
  /** Reporter-count buckets in the payload's low nibble: 3,4,5,6,7,8,9,10+. */
  reporterBuckets: Object.freeze([3, 4, 5, 6, 7, 8, 9, 10]),
});

// --- cell ids -------------------------------------------------------------------------------------------

const floorDiv = (a, b) => Math.floor(a / b);

// Half-open domain: -limit is IN, +limit is OUT (it is the same physical point as -limit).
function isValidE6(v, limit) {
  return Number.isFinite(v) && Number.isInteger(v) && v >= -limit && v < limit;
}

/**
 * The cell a fix falls in.
 * @param {number} latE6 latitude in micro-degrees (integer, [-90e6, +90e6) — half-open, see GRID)
 * @param {number} lonE6 longitude in micro-degrees (integer, [-180e6, +180e6) — half-open, see GRID)
 * @returns {{latCell:number, lonCell:number, cellId:number}}
 */
export function cellOf(latE6, lonE6) {
  if (!isValidE6(latE6, 90_000_000)) throw new Error(`cellOf: latitude ${latE6} is not an integer µ° in [-90e6, 90e6)`);
  if (!isValidE6(lonE6, 180_000_000)) throw new Error(`cellOf: longitude ${lonE6} is not an integer µ° in [-180e6, 180e6)`);
  const latCell = floorDiv(latE6, GRID.microDegPerCell);
  const lonCell = floorDiv(lonE6, GRID.microDegPerCell);
  return { latCell, lonCell, cellId: packCell(latCell, lonCell) };
}

/** cellId for a fix, when the parts are not needed. */
export function cellIdOf(latE6, lonE6) {
  return cellOf(latE6, lonE6).cellId;
}

/** Packs a (latCell, lonCell) pair into one integer. Offsets are non-negative, so this is order-stable. */
export function packCell(latCell, lonCell) {
  if (!Number.isInteger(latCell) || !Number.isInteger(lonCell)) {
    throw new Error(`packCell: cells must be integers (got ${latCell}, ${lonCell})`);
  }
  if (latCell < GRID.latCellMin || latCell > GRID.latCellMax) throw new Error(`packCell: latCell ${latCell} out of range`);
  if (lonCell < GRID.lonCellMin || lonCell > GRID.lonCellMax) throw new Error(`packCell: lonCell ${lonCell} out of range`);
  return (latCell - GRID.latCellMin) * GRID.lonSpan + (lonCell - GRID.lonCellMin);
}

/** Inverse of `packCell`. */
export function unpackCell(cellId) {
  if (!Number.isInteger(cellId) || cellId < 0) throw new Error(`unpackCell: ${cellId} is not a cell id`);
  const lonOffset = cellId % GRID.lonSpan;
  const latOffset = (cellId - lonOffset) / GRID.lonSpan;
  const latCell = latOffset + GRID.latCellMin;
  const lonCell = lonOffset + GRID.lonCellMin;
  if (latCell > GRID.latCellMax || lonCell > GRID.lonCellMax) throw new Error(`unpackCell: ${cellId} is out of range`);
  return { latCell, lonCell };
}

/**
 * The cell's bounding box in micro-degrees, HALF-OPEN: a fix at `maxLatE6` is NOT in this cell.
 * @returns {{latCell,lonCell,minLatE6,maxLatE6,minLonE6,maxLonE6,centerLat,centerLon}}
 */
export function cellBbox(cellId) {
  const { latCell, lonCell } = unpackCell(cellId);
  const size = GRID.microDegPerCell;
  const minLatE6 = latCell * size;
  const minLonE6 = lonCell * size;
  // No clipping, and no special case at the poles: because the domain is half-open, the last cell's box ends
  // exactly at 90.000000°/180.000000°, which is the excluded boundary rather than an impossible coordinate.
  // Every box is inside the domain by construction, so every fix in a box is a fix cellOf() accepts.
  return {
    latCell,
    lonCell,
    minLatE6,
    maxLatE6: minLatE6 + size,
    minLonE6,
    maxLonE6: minLonE6 + size,
    centerLat: (minLatE6 + size / 2) / 1e6,
    centerLon: (minLonE6 + size / 2) / 1e6,
  };
}

/** Rough metric size of a cell at a latitude, for the spec and the UI's honesty about resolution. */
export function cellSizeMetersAt(latDeg) {
  const sizeDeg = GRID.microDegPerCell / 1e6;
  const latM = sizeDeg * 111_320;
  const lonM = sizeDeg * 111_320 * Math.cos((latDeg * Math.PI) / 180);
  return { latM, lonM };
}

// --- aggregation ------------------------------------------------------------------------------------------

function reporterBucketOf(n) {
  const buckets = GRID.reporterBuckets;
  for (let i = 0; i < buckets.length; i += 1) {
    if (n <= buckets[i] || i === buckets.length - 1) {
      // 10+ collapses into the last bucket, which is a floor, not a lie: the UI says "10+".
      if (i === buckets.length - 1 && n > buckets[i]) return i;
      return i;
    }
  }
  return buckets.length - 1;
}

/**
 * Aggregates reports into cells. PRIVACY GATE: a cell with fewer than `minReporters` DISTINCT installs returns
 * `status: 'insufficient'` and `level: null` — it emits nothing, not a zero, so the UI can say "not enough
 * reports yet" instead of drawing a cold area that is actually an empty one.
 *
 * Same rules as v1, reusing v1's own code: one vote per install (latest `windowEnd`), IP-prefix cap/diversity
 * when prefixes are supplied, MAD outlier rejection with at least `minReporters` surviving inliers, and a fresh
 * organizer level winning outright.
 *
 * Pure: no clock, no I/O. `now` is required only so organizer freshness can be judged.
 *
 * @param {Array<{latE6:number, lonE6:number, level:number, peopleBucket?:number, installPubkey:string,
 *                windowEnd:number, receivedAt?:number, ipPrefix?:string|null}>} reports
 * @param {{now?:number, organizer?: Array<{cellId:number, level:number, updatedAt:number}>}} [opts]
 * @returns {{cells: Array<{cellId:number, status:'ok'|'insufficient', level:number|null, reporters:number,
 *            reporterBucket:number|null, inlierCount:number, rejectedCount:number, organizer:boolean}>}}
 */
export function aggregateCells(reports, opts = {}) {
  if (!Array.isArray(reports)) throw new Error('aggregateCells: reports must be an array');
  const now = Number.isFinite(opts.now) ? opts.now : 0;
  const organizer = new Map();
  for (const o of Array.isArray(opts.organizer) ? opts.organizer : []) {
    if (Number.isInteger(o?.cellId) && Number.isFinite(o?.level) && Number.isFinite(o?.updatedAt)) {
      organizer.set(o.cellId, o);
    }
  }

  const byCell = new Map();
  for (const r of reports) {
    if (!r || !Number.isFinite(r.level)) continue;
    let cellId;
    try {
      cellId = cellIdOf(r.latE6, r.lonE6);
    } catch {
      continue; // an out-of-range fix is dropped, never mapped to a made-up cell
    }
    if (!byCell.has(cellId)) byCell.set(cellId, new Map());
    const perInstall = byCell.get(cellId);
    // One vote per install: keep that install's latest report for this cell.
    const prev = perInstall.get(r.installPubkey);
    const newer = !prev ||
      (r.windowEnd ?? 0) > (prev.windowEnd ?? 0) ||
      ((r.windowEnd ?? 0) === (prev.windowEnd ?? 0) && (r.receivedAt ?? 0) > (prev.receivedAt ?? 0));
    if (newer) perInstall.set(r.installPubkey, r);
  }

  const cells = [];
  for (const cellId of [...byCell.keys()].sort((a, b) => a - b)) {
    const perInstall = byCell.get(cellId);
    const records = [...perInstall.values()].map((r) => ({
      level: r.level,
      ipPrefix: r.ipPrefix ?? null,
      windowEnd: r.windowEnd,
      receivedAt: r.receivedAt,
    }));
    const distinctReporters = perInstall.size;

    const org = organizer.get(cellId);
    const orgFresh = org &&
      org.updatedAt <= now + GRID.organizerFutureSkewSec &&
      now - org.updatedAt < GRID.organizerFreshSec;

    if (orgFresh) {
      // v1 §4.1: a fresh organizer level wins outright, even under the crowd floor. It is not a crowdstatistic —
      // it is an operator's statement — which is why it may emit with fewer than 3 reporters.
      cells.push({
        cellId,
        status: 'ok',
        level: org.level,
        reporters: distinctReporters,
        reporterBucket: reporterBucketOf(distinctReporters),
        inlierCount: 0,
        rejectedCount: 0,
        organizer: true,
      });
      continue;
    }

    const agg = aggregateReporterRecords(records);
    const enough = distinctReporters >= GRID.minReporters && !agg.sybilRejected && agg.level !== null;
    cells.push({
      cellId,
      status: enough ? 'ok' : 'insufficient',
      level: enough ? agg.level : null,
      reporters: distinctReporters,
      reporterBucket: enough ? reporterBucketOf(distinctReporters) : null,
      inlierCount: agg.inlierCount ?? 0,
      rejectedCount: agg.rejectedCount ?? 0,
      organizer: false,
    });
  }
  return { cells };
}

/**
 * What the UI should draw for one cell: 'no_data' (nobody reported), 'insufficient' (fewer than 3 distinct
 * reporters, so we say "not enough reports yet"), or 'ok' with the level. The three-way distinction is the whole
 * reason this module exists — a missing cell must never render as a cold one.
 */
export function lookupCell(aggregation, cellId) {
  const hit = (aggregation?.cells ?? []).find((c) => c.cellId === cellId);
  if (!hit) return { status: 'no_data', level: null, reporters: 0, reporterBucket: null };
  return {
    status: hit.status,
    level: hit.level,
    reporters: hit.reporters,
    reporterBucket: hit.reporterBucket,
  };
}

// --- v2 payload -------------------------------------------------------------------------------------------

/**
 * Payload v2, byte for byte (big-endian), 8 + 6·N bytes:
 *
 *   | 0 | 1 | key_id 1..8                                   |
 *   | 1 | 1 | kind 0x06 (HEATMAP, same as v1)               |
 *   | 2 | 1 | ver 0x02 (v1 frames keep 0x01)                |
 *   | 3 | 4 | snapshot_at u32 BE                            |
 *   | 7 | 1 | cell_count 1..16                              |
 *   | 8 | 6·N | cell records, ascending cell id, unique    |
 *
 * Cell record (6 B): bytes 0..4 = the 39-bit cell id, big-endian, with byte0 bit7 reserved and MUST be 0;
 * byte 5 high nibble = level (0..4, 0xF unknown), low nibble = reporter bucket index (0..7).
 */
export function encodeGridPayload({ cells, keyId = 1, snapshotAt = 0 }) {
  if (!Array.isArray(cells) || cells.length === 0) throw new Error('encodeGridPayload: needs at least one cell');
  if (cells.length > GRID.maxCellsPerPayload) {
    throw new Error(`encodeGridPayload: ${cells.length} cells, max ${GRID.maxCellsPerPayload}`);
  }
  if (!Number.isInteger(keyId) || keyId < 1 || keyId > 8) throw new Error(`encodeGridPayload: key_id ${keyId} not in 1..8`);
  if (!Number.isInteger(snapshotAt) || snapshotAt < 0 || snapshotAt > 0xffffffff) {
    throw new Error(`encodeGridPayload: snapshot_at ${snapshotAt} not a u32`);
  }
  const ids = cells.map((c) => c.cellId);
  for (let i = 1; i < ids.length; i += 1) {
    if (ids[i] <= ids[i - 1]) throw new Error('encodeGridPayload: cells must be unique and sorted by cell id');
  }
  // A record is only ever written from an aggregate that already cleared the floor, so a null level or a null
  // reporter bucket here is a caller bug, not a value to encode. Writing 0x0f for "no level" would put a cell on
  // the wire that says nothing (and 0x0f is the reader's no-level sentinel) — refuse instead of inventing.
  const maxLevel = HEAT_CONSTANTS.maxLevel;
  for (const c of cells) {
    if (!Number.isInteger(c.level) || c.level < 0 || c.level > maxLevel) {
      throw new Error(`encodeGridPayload: cell ${c.cellId} level ${c.level} not an integer in 0..${maxLevel}`);
    }
    if (!Number.isInteger(c.reporterBucket) || c.reporterBucket < 0 || c.reporterBucket >= GRID.reporterBuckets.length) {
      throw new Error(`encodeGridPayload: cell ${c.cellId} reporterBucket ${c.reporterBucket} not an integer in 0..${GRID.reporterBuckets.length - 1}`);
    }
  }

  const out = new Uint8Array(GRID.payloadHeaderLen + GRID.cellRecordLen * cells.length);
  out[0] = keyId;
  out[1] = HEAT_CONSTANTS.kindHeatmap;
  out[2] = GRID.payloadVersion;
  out[3] = (snapshotAt >>> 24) & 0xff;
  out[4] = (snapshotAt >>> 16) & 0xff;
  out[5] = (snapshotAt >>> 8) & 0xff;
  out[6] = snapshotAt & 0xff;
  out[7] = cells.length;
  cells.forEach((c, i) => {
    const at = GRID.payloadHeaderLen + i * GRID.cellRecordLen;
    const id = c.cellId;
    out[at] = Math.floor(id / 2 ** 32) & 0xff;
    out[at + 1] = Math.floor(id / 2 ** 24) & 0xff;
    out[at + 2] = Math.floor(id / 2 ** 16) & 0xff;
    out[at + 3] = Math.floor(id / 2 ** 8) & 0xff;
    out[at + 4] = id & 0xff;
    // Validated above: never a silent fallback nibble.
    out[at + 5] = ((c.level & 0x0f) << 4) | (c.reporterBucket & 0x0f);
  });
  return out;
}

/** Decodes a v2 payload. Any malformed field is a named rejection, never a guess. */
export function decodeGridPayload(bytes) {
  const buf = bytes instanceof Uint8Array ? bytes : Uint8Array.from(bytes ?? []);
  if (buf.length < GRID.payloadHeaderLen) return { ok: false, reason: 'too_short' };
  if (buf[0] === 0) return { ok: false, reason: 'key_id_zero' };
  if (buf[0] > 8) return { ok: false, reason: 'key_id_range' };
  if (buf[1] !== HEAT_CONSTANTS.kindHeatmap) return { ok: false, reason: 'wrong_kind' };
  if (buf[2] !== GRID.payloadVersion) return { ok: false, reason: 'wrong_version' };
  const snapshotAt = ((buf[3] << 24) | (buf[4] << 16) | (buf[5] << 8) | buf[6]) >>> 0;
  const count = buf[7];
  if (count === 0 || count > GRID.maxCellsPerPayload) return { ok: false, reason: 'cell_count_range' };
  if (buf.length !== GRID.payloadHeaderLen + GRID.cellRecordLen * count) return { ok: false, reason: 'payload_len_mismatch' };

  const cells = [];
  for (let i = 0; i < count; i += 1) {
    const at = GRID.payloadHeaderLen + i * GRID.cellRecordLen;
    if (buf[at] & 0x80) return { ok: false, reason: 'reserved_bit_set' };
    const id = buf[at] * 2 ** 32 + buf[at + 1] * 2 ** 24 + buf[at + 2] * 2 ** 16 + buf[at + 3] * 256 + buf[at + 4];
    const level = (buf[at + 5] >> 4) & 0x0f;
    const bucket = buf[at + 5] & 0x0f;
    // 0x0f is the READ-ONLY "no level" sentinel (v1 vocabulary, kept so a future writer can say "measured, but
    // suppressed"). A v2 encoder never writes it, and every level above maxLevel except that one is malformed.
    if (level > HEAT_CONSTANTS.maxLevel && level !== 0x0f) return { ok: false, reason: 'bad_level' };
    if (bucket >= GRID.reporterBuckets.length) return { ok: false, reason: 'bad_reporter_bucket' };
    if (cells.length > 0 && id <= cells[cells.length - 1].cellId) return { ok: false, reason: 'cells_not_ascending' };
    cells.push({ cellId: id, level: level === 0x0f ? null : level, reporterBucket: bucket });
  }
  return { ok: true, keyId: buf[0], snapshotAt, cells };
}
