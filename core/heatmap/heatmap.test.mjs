/**
 * HEAT-0 test suite: verifies heat_zones.json, GPS attribution, uplink signing & rate limit,
 * median + outlier rejection + organizer override aggregation, BCAST 0x06 encode/decode/relay,
 * GET /heatmap convergence, and byte-for-byte replay of core/heatmap/traces/heatmap_vectors.json.
 */

import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  HEAT_CONSTANTS,
  HeatmapAggregator,
  HeatmapClientStore,
  aggregateLevels,
  aggregateReporterRecords,
  attributeZone,
  bucketForPeople,
  buildHeatmapFrame,
  decodeHeatmapFrame,
  keyFromSeed,
  levelForPeople,
  loadHeatZones,
  packLevels,
  relayHeatmapFrame,
  signUplink,
  unpackLevels,
  verifyUplink,
} from './heatmap.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const ZONES_PATH = path.join(REPO_ROOT, 'fixtures/map/heat_zones.json');
const VECTORS_PATH = path.join(__dirname, 'traces/heatmap_vectors.json');

const zonesDoc = loadHeatZones(ZONES_PATH);
const vectors = JSON.parse(fs.readFileSync(VECTORS_PATH, 'utf8'));
const orgKeys = { 1: Buffer.from(vectors.test_keys.org_key_1.pubkey_hex, 'hex') };

test('heat_zones.json has 32 valid closed zones with zero http URLs', () => {
  const raw = fs.readFileSync(ZONES_PATH, 'utf8');
  assert.equal(raw.includes('http://'), false);
  assert.equal(raw.includes('https://'), false);
  assert.equal(zonesDoc.heat_zones_v, 1);
  assert.equal(zonesDoc.zone_count, 32);
  assert.equal(zonesDoc.zones[0].slug, 'stage-main');
  assert.equal(zonesDoc.zones[0].stage, 'Main Stage');
  assert.equal(zonesDoc.zones[1].slug, 'stage-garden');
  assert.equal(zonesDoc.zones[1].stage, 'Garden Stage');
});

test('people-range bucket & level mapping aligns with CrowdScale 0..4', () => {
  assert.equal(levelForPeople(0), 0);
  assert.equal(levelForPeople(24), 0);
  assert.equal(levelForPeople(25), 1);
  assert.equal(levelForPeople(99), 1);
  assert.equal(levelForPeople(100), 2);
  assert.equal(levelForPeople(299), 2);
  assert.equal(levelForPeople(300), 3);
  assert.equal(levelForPeople(999), 3);
  assert.equal(levelForPeople(1000), 4);
  assert.equal(bucketForPeople(-1), HEAT_CONSTANTS.bucketUnknown);
  assert.equal(bucketForPeople(Number.NaN), HEAT_CONSTANTS.bucketUnknown);
});

test('GPS zone attribution vectors replay identically and handle closed rings accurately', () => {
  const byName = new Map(vectors.zone_attribution.map((c) => [c.name, c]));
  assert.deepEqual(byName.get('main_stage_fresh_accurate').expected, { ok: true, zoneId: 0, reason: null });
  assert.deepEqual(byName.get('garden_stage_edge_age_120_acc_30').expected, { ok: true, zoneId: 1, reason: null });
  assert.deepEqual(byName.get('outside_all_zones_black_sea').expected, { ok: false, zoneId: null, reason: 'outside_zones' });

  for (const c of vectors.zone_attribution) {
    const res = attributeZone(zonesDoc.zones, c.fix, c.now_sec);
    assert.deepEqual(res, c.expected, `zone attribution mismatch on ${c.name}`);
  }

  // Every zone's own center must attribute to a valid zone (never falsely trapped in zone 0),
  // and points well outside Nibiru must return outside_zones.
  const t = 1797100000;
  for (const z of zonesDoc.zones) {
    const [lon, lat] = z.center;
    const res = attributeZone(zonesDoc.zones, { lat, lon, accuracyM: 10, fixTimestampSec: t - 5 }, t);
    assert.equal(res.ok, true, `center of zone ${z.id} (${z.slug}) should be inside a zone`);
    assert.ok(res.zoneId <= z.id, `zone ${z.id} center resolved to higher id ${res.zoneId}`);
  }
  const farOut = attributeZone(zonesDoc.zones, { lat: 43.95, lon: 28.62, accuracyM: 10, fixTimestampSec: t - 5 }, t);
  assert.deepEqual(farOut, { ok: false, zoneId: null, reason: 'outside_zones' });
});

test('uplink signing, verification, and rate-limit vectors replay identically', () => {
  for (const c of vectors.uplink_verification) {
    const res = verifyUplink(c.uplink, { zoneCount: zonesDoc.zone_count, nowSec: c.now_sec });
    assert.deepEqual(res, c.expected, `uplink check mismatch on ${c.name}`);
  }

  // Replay rate-limit check: 1 per 60 s per install
  const agg = new HeatmapAggregator({ zoneCount: zonesDoc.zone_count });
  const k0 = keyFromSeed(vectors.test_keys.install_keys[0].seed_hex);
  const t0 = 1797100000;
  const u1 = signUplink({ zone_id: 0, level: 2, people_range_bucket: 2, window_end: t0 - 10, privateKey: k0.privateKey, publicKey: k0.publicKey });
  assert.deepEqual(agg.submitUplink(u1, t0 - 10), { ok: true, reason: null });
  const u2 = signUplink({ zone_id: 1, level: 3, people_range_bucket: 3, window_end: t0, privateKey: k0.privateKey, publicKey: k0.publicKey });
  assert.deepEqual(agg.submitUplink(u2, t0 + 49), { ok: false, reason: 'rate_limited' });
  // Exactly 60 s later is allowed again!
  assert.deepEqual(agg.submitUplink(u2, t0 + 50), { ok: true, reason: null });
});

test('aggregation + outlier rejection + R1 Sybil IP-prefix vectors and per-reporter dedup', () => {
  for (const c of vectors.aggregation_cases) {
    assert.deepEqual(aggregateLevels(c.values), c.expected, `aggregation mismatch on ${c.name}`);
  }
  for (const c of vectors.sybil_aggregation_cases) {
    assert.deepEqual(aggregateReporterRecords(c.records), c.expected, `sybil aggregation mismatch on ${c.name}`);
  }

  // R1 end-to-end via HeatmapAggregator: 3 distinct installs from SAME IP prefix -> unknown!
  const sybilAgg = new HeatmapAggregator({ zoneCount: zonesDoc.zone_count });
  const tS = 1797100500;
  for (let i = 0; i < 3; i++) {
    const k = keyFromSeed(vectors.test_keys.install_keys[i].seed_hex);
    const u = signUplink({ zone_id: 5, level: 4, people_range_bucket: 4, window_end: tS - 5, privateKey: k.privateKey, publicKey: k.publicKey });
    assert.equal(sybilAgg.submitUplink(u, tS - 2, { ipPrefix: '203.0.113.0/24' }).ok, true);
  }
  const z5 = sybilAgg.aggregateZone(5, tS);
  assert.equal(z5.level, null);
  assert.equal(z5.source, 'unknown');
  assert.equal(z5.sybilRejected, true);
  assert.equal(z5.distinctPrefixes, 1);

  // Same install reporting 3 times over 3 minutes counts as ONLY 1 distinct reporter -> unknown!
  const agg = new HeatmapAggregator({ zoneCount: zonesDoc.zone_count });
  const k0 = keyFromSeed(vectors.test_keys.install_keys[0].seed_hex);
  const t0 = 1797100200;
  for (const offset of [-150, -80, -10]) {
    const u = signUplink({ zone_id: 4, level: 4, people_range_bucket: 4, window_end: t0 + offset, privateKey: k0.privateKey, publicKey: k0.publicKey });
    assert.equal(agg.submitUplink(u, t0 + offset).ok, true);
  }
  const z4 = agg.aggregateZone(4, t0);
  assert.equal(z4.reporterCount, 1);
  assert.equal(z4.level, null);
  assert.equal(z4.source, 'unknown');
});

test('valid HEATMAP BCAST 0x06 frame vectors (hop 0/1/2 + odd zone count) decode byte-for-byte', () => {
  for (const f of vectors.frames) {
    const res = decodeHeatmapFrame(f.frame_hex, orgKeys, { nowSec: f.now_sec });
    assert.equal(res.ok, true, `expected ok for ${f.name}, got ${res.reason}`);
    assert.deepEqual(res.frame, f.expected, `decoded mismatch for ${f.name}`);
    assert.equal(Buffer.from(f.frame_hex, 'hex').length, f.frame_len);
    assert.ok(f.frame_len <= 512, 'frame must fit 512-byte BLE limit');
  }
});

test('all decode error vectors fail with exact expected reason', () => {
  for (const e of vectors.decode_errors) {
    const res = decodeHeatmapFrame(e.frame_hex, orgKeys, { nowSec: e.now_sec });
    assert.equal(res.ok, false, `expected failure for ${e.name}`);
    assert.equal(res.reason, e.expected_reason, `wrong reason for ${e.name}`);
  }
});

test('client store converges BLE + GET /heatmap, newest wins, local organizer STAGE_UPDATE wins when <15m', () => {
  const store = new HeatmapClientStore({ orgKeys });
  const t0 = vectors.http_get_heatmap_example.snapshot_at;

  // Apply GET /heatmap signed blob
  const rHttp = store.applyHttpResponse(vectors.http_get_heatmap_example, t0 + 5);
  assert.equal(rHttp.ok, true);
  assert.equal(rHttp.applied, true);
  assert.equal(store.effectiveLevel(0, t0 + 5).level, 4); // organizer override baked into snapshot
  assert.equal(store.effectiveLevel(1, t0 + 5).level, 2); // crowdsourced median
  assert.equal(store.effectiveLevel(6, t0 + 5).level, null); // only 2 reporters -> unknown
  assert.equal(store.effectiveLevel(7, t0 + 5).level, 1); // organizer override with 0 crowd reports

  // Same snapshot arriving later via BLE hop 2 is ignored as not_newer
  const rBleDup = store.applyFrame(vectors.frames[2].frame_hex, t0 + 20);
  assert.equal(rBleDup.ok, true);
  assert.equal(rBleDup.applied, false);
  assert.equal(rBleDup.reason, 'not_newer');

  // Local fresh organizer STAGE_UPDATE overrides zone 1 for < 15 min
  store.recordOrganizerStageLevel(1, 4, t0 + 10);
  assert.equal(store.effectiveLevel(1, t0 + 100).level, 4);
  assert.equal(store.effectiveLevel(1, t0 + 100).source, 'organizer');

  // After snapshot TTL (300 s) expires, heatmap zones fall back to expired/null while fresh organizer (< 900 s) stays
  assert.equal(store.effectiveLevel(0, t0 + 301).source, 'expired');
  assert.equal(store.effectiveLevel(0, t0 + 301).level, null);
  assert.equal(store.effectiveLevel(1, t0 + 301).source, 'organizer');
  assert.equal(store.effectiveLevel(1, t0 + 301).level, 4);

  // After 15 min (900 s), organizer override also expires
  assert.equal(store.effectiveLevel(1, t0 + 910).level, null);

  // R2: a valid-signature frame dated > 60 s in the future MUST be rejected and MUST NOT block later valid snapshots
  const orgKey = keyFromSeed(vectors.test_keys.org_key_1.seed_hex);
  const futureLevels = Array(32).fill(null);
  futureLevels[0] = 0;
  const futureFrame = buildHeatmapFrame({
    keyId: 1,
    privateKey: orgKey.privateKey,
    publicKey: orgKey.publicKey,
    msgId: Buffer.from('f1f2f3f4f5f6f7f8', 'hex'),
    snapshotAt: t0 + 500,
    levels: futureLevels,
  });
  const rFuture = store.applyFrame(futureFrame, t0 + 10);
  assert.equal(rFuture.ok, false);
  assert.equal(rFuture.reason, 'future_timestamp');

  // Subsequent genuine snapshot at t0 + 90 still applies cleanly!
  const nextLevels = Array(32).fill(null);
  nextLevels[2] = 3;
  const nextFrame = buildHeatmapFrame({
    keyId: 1,
    privateKey: orgKey.privateKey,
    publicKey: orgKey.publicKey,
    msgId: Buffer.from('c1c2c3c4c5c6c7c8', 'hex'),
    snapshotAt: t0 + 90,
    levels: nextLevels,
  });
  const rNext = store.applyFrame(nextFrame, t0 + 95);
  assert.equal(rNext.ok, true);
  assert.equal(rNext.applied, true);
  assert.equal(store.effectiveLevel(2, t0 + 95).level, 3);
});

test('packLevels / unpackLevels round-trip max 64 zones within BCAST payload cap', () => {
  const levels64 = Array.from({ length: 64 }, (_, i) => (i % 6 === 5 ? null : i % 5));
  const packed = packLevels(levels64);
  assert.equal(packed.length, 32);
  const unpacked = unpackLevels(packed, 64);
  assert.equal(unpacked.ok, true);
  assert.deepEqual(unpacked.levels, levels64);

  const orgKey = keyFromSeed(vectors.test_keys.org_key_1.seed_hex);
  const frame64 = buildHeatmapFrame({
    keyId: 1,
    privateKey: orgKey.privateKey,
    publicKey: orgKey.publicKey,
    msgId: Buffer.from('0102030405060708', 'hex'),
    snapshotAt: 1797100500,
    levels: levels64,
  });
  const hop2 = relayHeatmapFrame(relayHeatmapFrame(frame64, '1111222233334444'), '5555666677778888');
  assert.equal(hop2.length, 38 + 16 + (8 + 32) + 64); // 158 B << 512 B
  const dec = decodeHeatmapFrame(hop2, orgKeys, { nowSec: 1797100510 });
  assert.equal(dec.ok, true);
  assert.deepEqual(dec.frame.levels, levels64);
});

test('buildSignedSnapshot reports the caller\'s effective reemit_sec without touching the signed frame', () => {
  const orgKey = keyFromSeed(vectors.test_keys.org_key_1.seed_hex);
  const agg = new HeatmapAggregator({ zoneCount: 32 });
  const t0 = 1797100000;
  const base = {
    keyId: 1,
    privateKey: orgKey.privateKey,
    publicKey: orgKey.publicKey,
    msgId: Buffer.from('a1a2a3a4a5a6a7a8', 'hex'),
    nowSec: t0,
  };

  const unconfigured = agg.buildSignedSnapshot(base);
  assert.equal(unconfigured.httpResponse.reemit_sec, HEAT_CONSTANTS.reemitSec, 'default stays 90');
  assert.equal(unconfigured.httpResponse.reemit_sec, 90);

  const fast = agg.buildSignedSnapshot({ ...base, reemitSec: 2 });
  assert.equal(fast.httpResponse.reemit_sec, 2, 'the effective interval is reported verbatim');

  // `reemit_sec` is envelope metadata only: the header (38 B, hop_count = 0) + payload preimage does not
  // contain it, so the wire frame is byte-identical and every phone still verifies it.
  assert.equal(fast.httpResponse.frame_hex, unconfigured.httpResponse.frame_hex);
  assert.equal(fast.httpResponse.frame_b64, unconfigured.httpResponse.frame_b64);
  const decoded = decodeHeatmapFrame(fast.httpResponse.frame_hex, orgKeys, { nowSec: t0 + 5 });
  assert.equal(decoded.ok, true, decoded.reason);
  assert.equal(decoded.frame.zoneCount, 32);
});
