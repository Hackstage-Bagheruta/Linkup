#!/usr/bin/env node
/**
 * Deterministic vector generator for HEAT-0 (ca5ccdb7).
 * Writes core/heatmap/traces/heatmap_vectors.json.
 * Pass --check to verify the committed vectors and fixtures/map/heat_zones.json match byte-for-byte.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  HEAT_CONSTANTS,
  HeatmapAggregator,
  PEOPLE_RANGE_BUCKETS,
  aggregateLevels,
  aggregateReporterRecords,
  attributeZone,
  buildHeatmapFrame,
  decodeHeatmapFrame,
  encodeHeatmapPayload,
  keyFromSeed,
  loadHeatZones,
  packLevels,
  relayHeatmapFrame,
  signUplink,
  srcIdFor,
  uplinkSignedBytes,
  verifyUplink,
} from './heatmap.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const ZONES_PATH = path.join(REPO_ROOT, 'fixtures/map/heat_zones.json');
const VECTORS_PATH = path.join(__dirname, 'traces/heatmap_vectors.json');

// RFC 8032 test vector 1 = SPEC §7.2 test organizer/server key_id = 1 (TEST ONLY, never production).
const ORG_KEY_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
// Deterministic test install seeds (TEST ONLY).
const INSTALL_SEEDS = [
  '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
  'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7',
  'f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5',
  '833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42',
  '1111111111111111111111111111111111111111111111111111111111111111',
  '2222222222222222222222222222222222222222222222222222222222222222',
];

const hex = (b) => Buffer.from(b).toString('hex');
const fromHex = (s) => Buffer.from(s, 'hex');

export function generateVectors() {
  const zonesDoc = loadHeatZones(ZONES_PATH);
  const zones = zonesDoc.zones;
  const zoneCount = zonesDoc.zone_count;

  const orgKey = keyFromSeed(ORG_KEY_SEED);
  const orgKeys = { 1: orgKey.publicKey };
  const installs = INSTALL_SEEDS.map((s) => keyFromSeed(s));

  const t0 = 1797100000;

  // 1. GPS zone attribution vectors
  const zoneAttributionCases = [
    {
      name: 'main_stage_fresh_accurate',
      now_sec: t0,
      fix: { lat: 43.96585, lon: 28.64305, accuracyM: 12, fixTimestampSec: t0 - 15 },
    },
    {
      name: 'garden_stage_edge_age_120_acc_30',
      now_sec: t0,
      fix: { lat: 43.96303, lon: 28.6452, accuracyM: 30, fixTimestampSec: t0 - 120 },
    },
    {
      name: 'stale_fix_121s_rejected',
      now_sec: t0,
      fix: { lat: 43.96585, lon: 28.64305, accuracyM: 10, fixTimestampSec: t0 - 121 },
    },
    {
      name: 'low_accuracy_31m_rejected',
      now_sec: t0,
      fix: { lat: 43.96585, lon: 28.64305, accuracyM: 31, fixTimestampSec: t0 - 5 },
    },
    {
      name: 'outside_all_zones_black_sea',
      now_sec: t0,
      fix: { lat: 43.955, lon: 28.655, accuracyM: 8, fixTimestampSec: t0 - 5 },
    },
  ].map((c) => {
    const res = attributeZone(zones, c.fix, c.now_sec);
    return { ...c, expected: res };
  });

  // 2. Uplink signing & verification vectors
  const validUplink = signUplink({
    zone_id: 0,
    level: 3,
    people_range_bucket: 3,
    window_end: t0 - 10,
    privateKey: installs[0].privateKey,
    publicKey: installs[0].publicKey,
  });
  const validPreimageHex = hex(uplinkSignedBytes(validUplink));

  const badSigUplink = {
    ...validUplink,
    sig: (validUplink.sig[0] === '0' ? '1' : '0') + validUplink.sig.slice(1),
  };
  const outOfRangeZoneUplink = signUplink({
    zone_id: zoneCount,
    level: 2,
    people_range_bucket: 2,
    window_end: t0 - 10,
    privateKey: installs[0].privateKey,
    publicKey: installs[0].publicKey,
  });
  const staleUplink = signUplink({
    zone_id: 1,
    level: 2,
    people_range_bucket: 2,
    window_end: t0 - 181,
    privateKey: installs[1].privateKey,
    publicKey: installs[1].publicKey,
  });
  const badLevelUplink = { ...validUplink, level: 5 };

  const uplinkCases = [
    { name: 'valid_main_stage_level_3', now_sec: t0, uplink: validUplink, preimage_hex: validPreimageHex },
    { name: 'tampered_signature', now_sec: t0, uplink: badSigUplink },
    { name: 'zone_id_out_of_range', now_sec: t0, uplink: outOfRangeZoneUplink },
    { name: 'window_end_stale_181s', now_sec: t0, uplink: staleUplink },
    { name: 'level_5_invalid', now_sec: t0, uplink: badLevelUplink },
  ].map((c) => ({
    ...c,
    expected: verifyUplink(c.uplink, { zoneCount, nowSec: c.now_sec }),
  }));

  // 3. Pure aggregation + outlier rejection vectors
  const aggregationCases = [
    { name: 'below_min_reporters_2', values: [3, 3] },
    { name: 'three_agreeing_reporters', values: [2, 3, 3] },
    { name: 'even_median_half_up', values: [1, 2, 3, 4] },
    { name: 'single_high_outlier_rejected', values: [1, 1, 1, 4] },
    { name: 'two_outliers_rejected_3_inliers_remain', values: [1, 1, 1, 4, 4] },
    { name: 'split_three_leaves_only_2_inliers_unknown', values: [0, 4, 4] },
    { name: 'boundary_spread_1_all_kept', values: [3, 4, 4] },
  ].map((c) => ({ ...c, expected: aggregateLevels(c.values) }));

  // 3b. Sybil IP-prefix diversity & per-prefix cap aggregation vectors (R1)
  const sybilAggregationCases = [
    {
      name: 'sybil_same_prefix_3_reporters_unknown',
      records: [
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 20 },
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 15 },
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 10 },
      ],
    },
    {
      name: 'sybil_two_prefixes_3_reporters_accepted',
      records: [
        { level: 3, ipPrefix: 'prefix-a', windowEnd: t0 - 20 },
        { level: 3, ipPrefix: 'prefix-a', windowEnd: t0 - 15 },
        { level: 2, ipPrefix: 'prefix-b', windowEnd: t0 - 10 },
      ],
    },
    {
      name: 'sybil_prefix_cap_2_blocks_majority_poisoning',
      // 4 fake reporters from prefix-a claiming Packed(4) are capped to 2;
      // 3 honest reporters across prefix-b & prefix-c saying Quiet(1) keep median at 1!
      records: [
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 25 },
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 20 },
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 15 },
        { level: 4, ipPrefix: 'prefix-a', windowEnd: t0 - 10 },
        { level: 1, ipPrefix: 'prefix-b', windowEnd: t0 - 12 },
        { level: 1, ipPrefix: 'prefix-b', windowEnd: t0 - 8 },
        { level: 1, ipPrefix: 'prefix-c', windowEnd: t0 - 5 },
      ],
    },
  ].map((c) => ({ ...c, expected: aggregateReporterRecords(c.records) }));
  // 4. End-to-end server aggregator scenario -> signed BCAST 0x06 frame + GET /heatmap blob
  const agg = new HeatmapAggregator({ zoneCount });
  // Zone 0 (Main Stage): 4 crowd reports [3, 3, 4, 0] across 2 prefixes -> outlier 0 rejected, median([3,3,4]) = 3,
  // THEN overridden by fresh organizer level 4 (< 15 min)!
  const z0Uplinks = [
    signUplink({ zone_id: 0, level: 3, people_range_bucket: 3, window_end: t0 - 30, privateKey: installs[0].privateKey, publicKey: installs[0].publicKey }),
    signUplink({ zone_id: 0, level: 3, people_range_bucket: 3, window_end: t0 - 25, privateKey: installs[1].privateKey, publicKey: installs[1].publicKey }),
    signUplink({ zone_id: 0, level: 4, people_range_bucket: 4, window_end: t0 - 20, privateKey: installs[2].privateKey, publicKey: installs[2].publicKey }),
    signUplink({ zone_id: 0, level: 0, people_range_bucket: 0, window_end: t0 - 15, privateKey: installs[3].privateKey, publicKey: installs[3].publicKey }),
  ];
  const z0Prefixes = ['prefix-a', 'prefix-a', 'prefix-b', 'prefix-c'];
  for (let i = 0; i < z0Uplinks.length; i++) {
    const r = agg.submitUplink(z0Uplinks[i], t0 - 10, { ipPrefix: z0Prefixes[i] });
    if (!r.ok) throw new Error(`unexpected uplink failure: ${r.reason}`);
  }
  // Rate-limit check: install[0] submitting again 20 s later must be rejected!
  const rateLimitedUplink = signUplink({
    zone_id: 1,
    level: 2,
    people_range_bucket: 2,
    window_end: t0,
    privateKey: installs[0].privateKey,
    publicKey: installs[0].publicKey,
  });
  const rateLimitResult = agg.submitUplink(rateLimitedUplink, t0 + 10);

  // Zone 1 (Garden Stage): 3 distinct reporters [2, 2, 3] -> crowd level 2 (no organizer override).
  // Use fresh timestamps >= t0 - 10 + 60 for installs[1..3] or use installs[4,5] + a fresh key.
  const z1Keys = [
    installs[4],
    installs[5],
    keyFromSeed('3333333333333333333333333333333333333333333333333333333333333333'),
  ];
  const z1Uplinks = [
    signUplink({ zone_id: 1, level: 2, people_range_bucket: 2, window_end: t0 - 12, privateKey: z1Keys[0].privateKey, publicKey: z1Keys[0].publicKey }),
    signUplink({ zone_id: 1, level: 2, people_range_bucket: 2, window_end: t0 - 8, privateKey: z1Keys[1].privateKey, publicKey: z1Keys[1].publicKey }),
    signUplink({ zone_id: 1, level: 3, people_range_bucket: 3, window_end: t0 - 5, privateKey: z1Keys[2].privateKey, publicKey: z1Keys[2].publicKey }),
  ];
  const z1Prefixes = ['prefix-a', 'prefix-b', 'prefix-b'];
  for (let i = 0; i < z1Uplinks.length; i++) {
    const r = agg.submitUplink(z1Uplinks[i], t0 - 2, { ipPrefix: z1Prefixes[i] });
    if (!r.ok) throw new Error(`unexpected z1 uplink failure: ${r.reason}`);
  }

  // Zone 6 (Promenade Bar): only 2 distinct reporters -> unknown (0x0F).
  const z6Keys = [
    keyFromSeed('4444444444444444444444444444444444444444444444444444444444444444'),
    keyFromSeed('5555555555555555555555555555555555555555555555555555555555555555'),
  ];
  for (const k of z6Keys) {
    agg.submitUplink(
      signUplink({ zone_id: 6, level: 4, people_range_bucket: 4, window_end: t0 - 5, privateKey: k.privateKey, publicKey: k.publicKey }),
      t0 - 1,
    );
  }

  // Organizer overrides:
  // - Zone 0 fresh (10 min old < 15 min) -> level 4 wins over crowd 3
  // - Zone 2 stale (15 min old == 900 s, NOT < 900 s) -> ignored -> unknown
  // - Zone 7 fresh (2 min old) with 0 crowd reports -> level 1 wins!
  agg.setOrganizerLevel(0, 4, t0 - 600);
  agg.setOrganizerLevel(2, 3, t0 - 900);
  agg.setOrganizerLevel(7, 1, t0 - 120);

  const snapshot = agg.buildSignedSnapshot({
    keyId: 1,
    privateKey: orgKey.privateKey,
    publicKey: orgKey.publicKey,
    msgId: fromHex('a1a2a3a4a5a6a7a8'),
    nowSec: t0,
    ttlSec: HEAT_CONSTANTS.ttlSec,
  });

  const frameHop0 = snapshot.frame;
  const frameHop1 = relayHeatmapFrame(frameHop0, '1122334455667788');
  const frameHop2 = relayHeatmapFrame(frameHop1, '8877665544332211');

  // Verify all 3 hop levels decode cleanly
  const dec0 = decodeHeatmapFrame(frameHop0, orgKeys, { nowSec: t0 + 10 });
  const dec1 = decodeHeatmapFrame(frameHop1, orgKeys, { nowSec: t0 + 10 });
  const dec2 = decodeHeatmapFrame(frameHop2, orgKeys, { nowSec: t0 + 10 });
  if (!dec0.ok || !dec1.ok || !dec2.ok) {
    throw new Error('valid heatmap frames failed decode');
  }

  // Also test odd zone_count (5 zones -> 3 packed bytes, low nibble of byte 2 = 0x0F)
  const oddLevels = [0, 1, 2, 3, 4];
  const frameOdd = buildHeatmapFrame({
    keyId: 1,
    privateKey: orgKey.privateKey,
    publicKey: orgKey.publicKey,
    msgId: fromHex('b1b2b3b4b5b6b7b8'),
    snapshotAt: t0,
    ttlSec: 300,
    levels: oddLevels,
  });

  // 5. Decode error vectors (every invalid wire case must be rejected)
  const makeMutated = (base, fn) => {
    const copy = Buffer.from(base);
    fn(copy);
    return copy;
  };
  const payloadOff = HEAT_CONSTANTS.headerLen;

  const decodeErrorSpecs = [
    {
      name: 'key_id_zero_self_signed_forbidden',
      frame: makeMutated(frameHop0, (b) => { b[payloadOff] = 0x00; }),
      expected_reason: 'bad_key_id',
    },
    {
      name: 'unknown_key_id_2',
      frame: makeMutated(frameHop0, (b) => { b[payloadOff] = 0x02; }),
      expected_reason: 'unknown_key_id',
    },
    {
      name: 'wrong_bcast_kind_0x05',
      frame: makeMutated(frameHop0, (b) => { b[payloadOff + 1] = 0x05; }),
      expected_reason: 'bad_kind',
    },
    {
      name: 'unsupported_payload_version_2',
      frame: makeMutated(frameHop0, (b) => { b[payloadOff + 2] = 0x02; }),
      expected_reason: 'bad_payload_ver',
    },
    {
      name: 'snapshot_at_mismatch_header_created_at',
      frame: makeMutated(frameHop0, (b) => { b.writeUInt32BE(t0 + 1, payloadOff + 3); }),
      expected_reason: 'timestamp_mismatch',
    },
    {
      name: 'invalid_nibble_value_5',
      frame: makeMutated(frameHop0, (b) => { b[payloadOff + 8] = 0x5f; }),
      expected_reason: 'invalid_level_nibble',
    },
    {
      name: 'invalid_odd_padding_nibble_not_0x0f',
      frame: makeMutated(frameOdd, (b) => { b[payloadOff + 8 + 2] = 0x40; }),
      expected_reason: 'invalid_padding_nibble',
    },
    {
      name: 'zone_count_zero',
      frame: makeMutated(frameHop0, (b) => { b[payloadOff + 7] = 0; }),
      expected_reason: 'invalid_zone_count',
    },
    {
      name: 'reserved_src_id_all_zero',
      frame: makeMutated(frameHop0, (b) => { b.fill(0x00, 20, 28); }),
      expected_reason: 'src_id_reserved',
    },
    {
      name: 'ttl_exceeds_300s_cap',
      frame: makeMutated(frameHop0, (b) => { b.writeUInt16BE(301, 18); }),
      expected_reason: 'bad_ttl',
    },
    {
      name: 'tampered_signature_byte',
      frame: makeMutated(frameHop0, (b) => { b[b.length - 1] ^= 0x01; }),
      expected_reason: 'bad_signature',
    },
    {
      name: 'expired_frame_at_t0_plus_301',
      frame: frameHop0,
      now_sec: t0 + 301,
      expected_reason: 'expired',
    },
    {
      name: 'future_frame_beyond_clock_skew',
      frame: frameHop0,
      now_sec: t0 - 61,
      expected_reason: 'future_timestamp',
    },
  ];

  const decodeErrors = decodeErrorSpecs.map((spec) => {
    const res = decodeHeatmapFrame(spec.frame, orgKeys, { nowSec: spec.now_sec ?? t0 + 10 });
    if (res.ok || res.reason !== spec.expected_reason) {
      throw new Error(`decode error vector ${spec.name}: expected ${spec.expected_reason}, got ${JSON.stringify(res)}`);
    }
    return {
      name: spec.name,
      now_sec: spec.now_sec ?? t0 + 10,
      frame_hex: hex(spec.frame),
      expected_reason: spec.expected_reason,
    };
  });

  return {
    spec_version: '1.6',
    generated_by: 'core/heatmap/gen_heatmap.mjs',
    constants: HEAT_CONSTANTS,
    people_range_buckets: PEOPLE_RANGE_BUCKETS,
    test_keys: {
      org_key_1: {
        key_id: 1,
        seed_hex: ORG_KEY_SEED,
        pubkey_hex: hex(orgKey.publicKey),
        org_src_id_hex: hex(srcIdFor(orgKey.publicKey)),
      },
      install_keys: INSTALL_SEEDS.map((seed, idx) => ({
        index: idx,
        seed_hex: seed,
        pubkey_hex: hex(installs[idx].publicKey),
        src_id_hex: hex(srcIdFor(installs[idx].publicKey)),
      })),
    },
    zone_attribution: zoneAttributionCases,
    uplink_verification: uplinkCases,
    rate_limit_check: {
      install_pubkey: installs[0].publicKey.toString('hex'),
      first_accepted_at: t0 - 10,
      second_attempt_at: t0 + 10,
      expected: rateLimitResult,
    },
    aggregation_cases: aggregationCases,
    sybil_aggregation_cases: sybilAggregationCases,
    frames: [
      {
        name: 'nibiru_32_zones_hop0',
        now_sec: t0 + 10,
        frame_hex: hex(frameHop0),
        frame_len: frameHop0.length,
        payload_hex: hex(encodeHeatmapPayload({ keyId: 1, snapshotAt: t0, levels: snapshot.levels })),
        expected: dec0.frame,
      },
      {
        name: 'nibiru_32_zones_hop1',
        now_sec: t0 + 10,
        frame_hex: hex(frameHop1),
        frame_len: frameHop1.length,
        expected: dec1.frame,
      },
      {
        name: 'nibiru_32_zones_hop2',
        now_sec: t0 + 10,
        frame_hex: hex(frameHop2),
        frame_len: frameHop2.length,
        expected: dec2.frame,
      },
      {
        name: 'odd_5_zones_hop0',
        now_sec: t0 + 10,
        frame_hex: hex(frameOdd),
        frame_len: frameOdd.length,
        expected: decodeHeatmapFrame(frameOdd, orgKeys, { nowSec: t0 + 10 }).frame,
      },
    ],
    http_get_heatmap_example: snapshot.httpResponse,
    decode_errors: decodeErrors,
  };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const check = process.argv.includes('--check');
  const vectors = generateVectors();
  const rendered = JSON.stringify(vectors, null, 2) + '\n';

  if (check) {
    if (!fs.existsSync(VECTORS_PATH)) {
      console.error(`FAIL: missing ${VECTORS_PATH}`);
      process.exit(1);
    }
    const existing = fs.readFileSync(VECTORS_PATH, 'utf8');
    if (existing !== rendered) {
      console.error(`FAIL: ${VECTORS_PATH} is out of date. Run: node core/heatmap/gen_heatmap.mjs`);
      process.exit(1);
    }
    console.log(
      `OK: ${path.relative(REPO_ROOT, VECTORS_PATH)} up to date (${vectors.frames.length} frames, ${vectors.decode_errors.length} decode errors, ${vectors.aggregation_cases.length} aggregation cases, ${vectors.zone_attribution.length} zone cases).`,
    );
    process.exit(0);
  }

  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, rendered, 'utf8');
  console.log(`Wrote ${path.relative(REPO_ROOT, VECTORS_PATH)} (${Buffer.byteLength(rendered)} bytes).`);
}
