#!/usr/bin/env node
/**
 * PRIV-KEYLINK vectors: crowd key derivation + one signed /crowd uplink per seed.
 * Pass --check to verify core/heatmap/traces/crowd_key_vectors.json byte-for-byte.
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { keyFromSeed, signUplink, uplinkSignedBytes, verifyUplink } from './heatmap.mjs';
import { CROWD_KEY, deriveCrowdSeed, crowdKeyFromReportSeed, isUsableInstallPubkey } from './crowd_key.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '..', '..');
const VECTORS_PATH = path.join(__dirname, 'traces', 'crowd_key_vectors.json');
const hex = (b) => Buffer.from(b).toString('hex');

// TEST ONLY seeds: the six heatmap install seeds, the LOW-6 reporter-a seed, and two edge patterns.
const low6 = (label) => hex(crypto.createHash('sha256').update(`linkup-low6-test-${label}`).digest());
const SEEDS = [
  ['heat_install_0', '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb'],
  ['heat_install_1', 'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7'],
  ['heat_install_2', 'f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5'],
  ['heat_install_3', '833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42'],
  ['heat_install_4', '1111111111111111111111111111111111111111111111111111111111111111'],
  ['heat_install_5', '2222222222222222222222222222222222222222222222222222222222222222'],
  ['low6_reporter_a', low6('reporter-a')],
  ['all_zero', '00'.repeat(32)],
  ['all_ff', 'ff'.repeat(32)],
];
const WINDOW_END = 1797100000;

export function generateVectors() {
  const derive = SEEDS.map(([id, reportSeed]) => {
    const report = keyFromSeed(reportSeed);
    const crowd = crowdKeyFromReportSeed(reportSeed);
    if (crowd.seedHex !== deriveCrowdSeed(reportSeed)) throw new Error(`${id}: derive not deterministic`);
    if (hex(crowd.publicKey) === hex(report.publicKey)) throw new Error(`${id}: crowd key equals report key`);
    if (!isUsableInstallPubkey(crowd.publicKey)) throw new Error(`${id}: crowd pubkey hits the reserved hash`);
    const uplink = signUplink({
      zone_id: 3, level: 2, people_range_bucket: 1, window_end: WINDOW_END,
      privateKey: crowd.privateKey, publicKey: crowd.publicKey,
    });
    const v = verifyUplink(uplink, { zoneCount: 8, nowSec: WINDOW_END });
    if (!v.ok) throw new Error(`${id}: uplink does not verify (${v.reason})`);
    return {
      id,
      input: { report_seed: reportSeed },
      expected: {
        report_pubkey: hex(report.publicKey),
        crowd_seed: crowd.seedHex,
        crowd_pubkey: hex(crowd.publicKey),
        crowd_uplink: {
          preimage: hex(uplinkSignedBytes(uplink)),
          body: uplink,
        },
      },
    };
  });
  return {
    spec: 'docs/spec/HEAT.md §3.1 (PRIV-KEYLINK)',
    generated_by: 'core/heatmap/gen_crowd_key.mjs',
    constants: {
      hkdf_hash: CROWD_KEY.hkdfHash,
      hkdf_salt: CROWD_KEY.hkdfSaltHex,
      hkdf_info_ascii: CROWD_KEY.hkdfInfo,
      seed_bytes: CROWD_KEY.seedBytes,
    },
    derive,
    errors: [
      { id: 'seed_too_short', input: { report_seed: 'ab'.repeat(31) }, expected: { error: 'invalid_seed' } },
      { id: 'seed_uppercase', input: { report_seed: 'AB'.repeat(32) }, expected: { error: 'invalid_seed' } },
      { id: 'seed_not_hex', input: { report_seed: 'zz'.repeat(32) }, expected: { error: 'invalid_seed' } },
    ],
  };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const vectors = generateVectors();
  for (const e of vectors.errors) {
    let threw = false;
    try { deriveCrowdSeed(e.input.report_seed); } catch { threw = true; }
    if (!threw) throw new Error(`${e.id}: expected an error`);
  }
  const rendered = JSON.stringify(vectors, null, 2) + '\n';
  if (process.argv.includes('--check')) {
    if (!fs.existsSync(VECTORS_PATH) || fs.readFileSync(VECTORS_PATH, 'utf8') !== rendered) {
      console.error(`FAIL: ${path.relative(REPO_ROOT, VECTORS_PATH)} is out of date. Run: node core/heatmap/gen_crowd_key.mjs`);
      process.exit(1);
    }
    console.log(`OK: ${path.relative(REPO_ROOT, VECTORS_PATH)} up to date (${vectors.derive.length} derive cases).`);
    process.exit(0);
  }
  fs.writeFileSync(VECTORS_PATH, rendered, 'utf8');
  console.log(`Wrote ${path.relative(REPO_ROOT, VECTORS_PATH)}`);
}
