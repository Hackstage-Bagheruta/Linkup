#!/usr/bin/env node
/**
 * Deterministic generator & verifier for core/signal/traces/parity_vectors.json.
 *
 * Usage:
 *   node core/signal/gen_parity.mjs          # regenerate parity_vectors.json
 *   node core/signal/gen_parity.mjs --check  # regenerate in memory and byte-compare
 *
 * Pure, zero-dependency. Does NOT modify frozen defaults (Q=0.125, R=4.0, p=11).
 */

import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join, resolve } from 'node:path';

import {
  DEFAULT_KALMAN_CONFIG,
  RssiKalmanFilter,
  DEFAULT_COMPASS_GATE_CONFIG,
  CompassGate,
  DEFAULT_HLL_PRECISION,
  HyperLogLog,
  normalizeBleAddress,
  hash64,
} from './index.mjs';

const __dirname = dirname(fileURLToPath(import.meta.url));
export const TRACES_PATH = join(__dirname, 'traces', 'rssi_traces.json');
export const PARITY_PATH = join(__dirname, 'traces', 'parity_vectors.json');

/**
 * Round a finite IEEE-754 double to 15 significant digits for cross-language
 * JSON parity (Kotlin Double / Swift Double / JS Number).
 *
 * @param {number} n
 * @returns {number}
 */
function sig15(n) {
  if (Object.is(n, -0) || n === 0) return 0;
  return Number(n.toPrecision(15));
}

/**
 * Format an unsigned 64-bit BigInt as "0x" + 16 lowercase hex digits.
 *
 * @param {bigint} v
 * @returns {string}
 */
function toHex64(v) {
  return '0x' + v.toString(16).padStart(16, '0');
}

/**
 * Format fixed synthetic BLE MAC for integer index i in [0, 16_777_215]:
 * "02:00:00:XX:YY:ZZ" (locally-administered unicast prefix 0x02).
 *
 * @param {number} i
 * @returns {string}
 */
export function parityHllMac(i) {
  const b3 = ((i >>> 16) & 0xff).toString(16).padStart(2, '0');
  const b4 = ((i >>> 8) & 0xff).toString(16).padStart(2, '0');
  const b5 = (i & 0xff).toString(16).padStart(2, '0');
  return `02:00:00:${b3}:${b4}:${b5}`;
}

const HASH64_TEST_ADDRESSES = [
  'AA:BB:CC:DD:EE:FF',
  'aa:bb:cc:dd:ee:ff',
  'AA-BB-CC-DD-EE-FF',
  '  aabbccddeeff  ',
  '00:00:00:00:00:00',
  'FF:FF:FF:FF:FF:FF',
  '01:23:45:67:89:AB',
  '01-23-45-67-89-ab',
  'DE:AD:BE:EF:00:01',
  'de-ad-be-ef-00-01',
  'CA:FE:BA:BE:12:34',
  '02:00:00:00:00:00',
  '02:00:00:00:00:01',
  '02:00:00:00:00:ff',
  '02:00:00:00:27:0f',
  '11:22:33:44:55:66',
  '77:88:99:aa:bb:cc',
  'F0:E1:D2:C3:B4:A5',
  '98:76:54:32:10:FE',
  '4c:32:75:9a:bc:d0',
];

const COMPASS_HEADING_SEQUENCE = [
  320.0, // outside (-35 deg from 355)
  332.5, // enters on CCW edge (-22.5 deg -> abs 22.5 <= 22.5)
  355.0, // dead center (0 deg)
  5.0,   // wrap-around CW (+10 deg -> inside)
  17.5,  // CW edge (+22.5 deg -> inside)
  19.0,  // hysteresis band (+24.0 deg <= 25.5 -> stays inside)
  20.5,  // hysteresis exit edge (+25.5 deg <= 25.5 -> stays inside)
  21.0,  // exits gate (+26.0 deg > 25.5 -> outside)
  19.5,  // returning inside hysteresis (+24.5 deg -> stays outside until <= 22.5)
  17.5,  // re-enters on CW edge (+22.5 deg -> inside)
  175.0, // opposite side (+180 deg -> outside)
  332.0, // just outside CCW (-23.0 deg -> outside)
  333.0, // enters CCW (-22.0 deg -> inside)
  329.0, // exits CCW (-26.0 deg -> outside)
];

/**
 * Generate the complete golden parity vector document from frozen core/signal/
 * defaults and core/signal/traces/rssi_traces.json.
 */
export function generateParityVectors() {
  const tracesDoc = JSON.parse(readFileSync(TRACES_PATH, 'utf8'));
  const kalmanCfg = { ...DEFAULT_KALMAN_CONFIG, ...(tracesDoc.config ?? {}) };

  // 1. Kalman traces: filtered RSSI + distance per sample (15 sig digits)
  const kalman_traces = tracesDoc.traces.map((trace) => {
    const kf = new RssiKalmanFilter(kalmanCfg);
    const samples = trace.samples_dbm.map((rawRssi, index) => {
      const out = kf.update(rawRssi);
      return {
        index,
        raw_rssi_dbm: rawRssi,
        filtered_rssi_dbm: sig15(out.filteredRssiDbm),
        distance_m: sig15(out.distanceM),
        proximity: out.proximity,
      };
    });
    return {
      name: trace.name,
      samples,
    };
  });

  // 2. hash64 for 20 normalized BLE addresses (incl. lowercase/dash/whitespace variants)
  const hash64_vectors = HASH64_TEST_ADDRESSES.map((input) => {
    const bytes = normalizeBleAddress(input);
    const canonical = String.fromCharCode(...bytes);
    const h = hash64(bytes);
    return {
      input,
      canonical,
      hash64_hex: toHex64(h),
      hash64_dec: h.toString(10),
    };
  });

  // 3. HLL checkpoints for N in {100, 1000, 10000} with fixed ID format
  const hllCheckpoints = [100, 1000, 10000];
  const hll = new HyperLogLog(DEFAULT_HLL_PRECISION);
  let inserted = 0;
  const hll_checkpoints = hllCheckpoints.map((targetN) => {
    while (inserted < targetN) {
      hll.add(parityHllMac(inserted));
      inserted += 1;
    }
    const est = hll.estimate();
    let nonzero = 0;
    for (let j = 0; j < hll.m; j++) {
      if (hll.registers[j] !== 0) nonzero += 1;
    }
    return {
      count: targetN,
      id_range: `0..${targetN - 1}`,
      estimate: sig15(est),
      rounded_estimate: Math.round(est),
      relative_error_pct: Number(((Math.abs(est - targetN) / targetN) * 100).toFixed(6)),
      nonzero_registers: nonzero,
      registers_hash64_hex: toHex64(hash64(hll.registers)),
    };
  });

  // 4. Compass gate sequence (wrap-around across 355°/0° + hysteresis)
  const targetBearingDeg = 355.0;
  const gate = new CompassGate(DEFAULT_COMPASS_GATE_CONFIG);
  const compass_steps = COMPASS_HEADING_SEQUENCE.map((headingDeg, index) => {
    const out = gate.evaluate(headingDeg, targetBearingDeg);
    return {
      index,
      heading_deg: headingDeg,
      in_gate: out.inGate,
      signed_error_deg: sig15(out.signedErrorDeg),
      abs_error_deg: sig15(out.absErrorDeg),
      normalized_offset: sig15(out.normalizedOffset),
    };
  });

  return {
    schema_version: 1,
    generator: 'core/signal/gen_parity.mjs',
    frozen_defaults: {
      kalman: {
        processNoiseQ: kalmanCfg.processNoiseQ,
        measurementNoiseR: kalmanCfg.measurementNoiseR,
        txPowerDbm: kalmanCfg.txPowerDbm,
        pathLossExponent: kalmanCfg.pathLossExponent,
        minDistanceM: kalmanCfg.minDistanceM,
        maxDistanceM: kalmanCfg.maxDistanceM,
      },
      compass: {
        halfWindowDeg: DEFAULT_COMPASS_GATE_CONFIG.halfWindowDeg,
        hysteresisDeg: DEFAULT_COMPASS_GATE_CONFIG.hysteresisDeg,
        smoothingAlpha: DEFAULT_COMPASS_GATE_CONFIG.smoothingAlpha,
      },
      hll: {
        precision: DEFAULT_HLL_PRECISION,
        m: hll.m,
        memory_bytes: hll.memoryBytes(),
        serialized_bytes: hll.serializedBytes(),
      },
    },
    kalman_traces,
    hash64_vectors,
    hll_vectors: {
      precision: DEFAULT_HLL_PRECISION,
      id_format: '02:00:00:%02x:%02x:%02x',
      id_formula: 'i in [0, count - 1]: b3=(i>>16)&0xff, b4=(i>>8)&0xff, b5=i&0xff',
      checkpoints: hll_checkpoints,
    },
    compass_gate_vectors: {
      target_bearing_deg: targetBearingDeg,
      half_window_deg: DEFAULT_COMPASS_GATE_CONFIG.halfWindowDeg,
      hysteresis_deg: DEFAULT_COMPASS_GATE_CONFIG.hysteresisDeg,
      steps: compass_steps,
    },
  };
}

export const FLOAT_REL_TOL = 1e-12;
export const FLOAT_ABS_TOL = 1e-12;

const FLOAT_FIELDS = new Set([
  'filtered_rssi_dbm',
  'distance_m',
  'estimate',
  'relative_error_pct',
  'signed_error_deg',
  'abs_error_deg',
  'normalized_offset',
  'heading_deg',
  'target_bearing_deg',
  'half_window_deg',
  'hysteresis_deg',
  'processNoiseQ',
  'measurementNoiseR',
  'txPowerDbm',
  'pathLossExponent',
  'minDistanceM',
  'maxDistanceM',
]);

/**
 * Semantically compare committed parity vectors against regenerated output:
 * - Object keys, array lengths, booleans, nulls, strings (incl. hex), and integer fields: exact ===
 * - Floating-point fields: |a - b| <= max(absTol, relTol * max(|a|, |b|)) (default 1e-12)
 *
 * Tolerates 1-ULP libm Math.pow/Math.log differences across OS/Node versions
 * while keeping the committed parity_vectors.json golden file intact.
 *
 * @param {unknown} actual
 * @param {unknown} expected
 * @param {{ relTol?: number, absTol?: number }} [opts]
 * @returns {{ ok: boolean, diffs: string[] }}
 */
export function compareParityVectors(actual, expected, opts = {}) {
  const relTol = opts.relTol ?? FLOAT_REL_TOL;
  const absTol = opts.absTol ?? FLOAT_ABS_TOL;
  const diffs = [];

  function walk(a, e, path, key) {
    if (diffs.length >= 20) return;

    if (e === null || a === null) {
      if (a !== e) diffs.push(`${path}: actual=${JSON.stringify(a)} !== expected=${JSON.stringify(e)}`);
      return;
    }

    if (Array.isArray(e)) {
      if (!Array.isArray(a)) {
        diffs.push(`${path}: expected array, got ${typeof a}`);
        return;
      }
      if (a.length !== e.length) {
        diffs.push(`${path}: array length actual=${a.length} !== expected=${e.length}`);
        return;
      }
      for (let i = 0; i < e.length; i++) {
        walk(a[i], e[i], `${path}[${i}]`, null);
      }
      return;
    }

    if (typeof e === 'object') {
      if (typeof a !== 'object' || Array.isArray(a)) {
        diffs.push(`${path}: expected object, got ${Array.isArray(a) ? 'array' : typeof a}`);
        return;
      }
      const eKeys = Object.keys(e).sort();
      const aKeys = Object.keys(a).sort();
      if (aKeys.length !== eKeys.length || aKeys.some((k, idx) => k !== eKeys[idx])) {
        diffs.push(`${path}: object keys mismatch actual=[${aKeys.join(',')}] expected=[${eKeys.join(',')}]`);
        return;
      }
      for (const k of eKeys) {
        walk(a[k], e[k], path ? `${path}.${k}` : k, k);
      }
      return;
    }

    if (typeof e === 'number') {
      if (typeof a !== 'number' || !Number.isFinite(a) || !Number.isFinite(e)) {
        diffs.push(`${path}: non-finite or non-number actual=${a}, expected=${e}`);
        return;
      }
      if (key !== null && FLOAT_FIELDS.has(key)) {
        const diff = Math.abs(a - e);
        const bound = Math.max(absTol, relTol * Math.max(Math.abs(a), Math.abs(e)));
        if (diff > bound) {
          diffs.push(`${path}: float drift actual=${a}, expected=${e}, diff=${diff} > bound=${bound}`);
        }
      } else if (a !== e) {
        diffs.push(`${path}: exact integer mismatch actual=${a} !== expected=${e}`);
      }
      return;
    }

    if (a !== e) {
      diffs.push(`${path}: actual=${JSON.stringify(a)} !== expected=${JSON.stringify(e)}`);
    }
  }

  walk(actual, expected, '$', null);
  return { ok: diffs.length === 0, diffs };
}

/**
 * Serialize parity vectors as canonical UTF-8 JSON with LF line endings.
 * @returns {string}
 */
export function serializeParityVectors() {
  return JSON.stringify(generateParityVectors(), null, 2) + '\n';
}

// CLI entrypoint
const isMain =
  Boolean(process.argv[1]) &&
  resolve(fileURLToPath(import.meta.url)).toLowerCase() === resolve(process.argv[1]).toLowerCase();

if (isMain) {
  const checkMode = process.argv.includes('--check');

  if (checkMode) {
    const actualDoc = JSON.parse(readFileSync(PARITY_PATH, 'utf8'));
    const expectedDoc = generateParityVectors();
    const res = compareParityVectors(actualDoc, expectedDoc);
    if (!res.ok) {
      console.error(`FAIL: ${PARITY_PATH} differs semantically from regenerated output:`);
      for (const d of res.diffs) console.error(`  - ${d}`);
      process.exit(1);
    }
    console.log(
      `OK: parity_vectors.json matches semantically (exact ints/strings/hex, doubles within rel/abs ${FLOAT_REL_TOL}).`
    );
  } else {
    const expected = Buffer.from(serializeParityVectors(), 'utf8');
    writeFileSync(PARITY_PATH, expected);
    console.log(`Wrote ${PARITY_PATH} (${expected.length} bytes).`);
  }
}
