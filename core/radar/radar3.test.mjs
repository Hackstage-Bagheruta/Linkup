import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RADAR3,
  quantizeE7,
  accuracyDm,
  encodePlaintext,
  decodePlaintext,
  x25519PublicHex,
  x25519Shared,
  deriveLocKey,
  locHeader,
  sealLoc,
  openLoc,
  senderDecision,
  stopTargets,
  applyReceived,
  cachedFix,
  radarPlot,
  gpsPrecision,
  initialBearingDegrees,
  haversineMeters,
  normalizeDegrees,
} from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'radar3_vectors.json'), 'utf8'));
const V13 = JSON.parse(fs.readFileSync(path.join(__dirname, '..', '..', 'fixtures', 'ble-v1.3.json'), 'utf8'));
const K = V13.test_keys;
const TOL = V.float_tolerance;

function keyFor(src, dst) {
  const [mine, peer] = src.startsWith('a1') ? [K.x25519_a.private_hex, K.x25519_b.public_hex] : [K.x25519_b.private_hex, K.x25519_a.public_hex];
  return deriveLocKey(x25519Shared(mine, peer), src, dst);
}

function close(actual, expected, msg) {
  if (typeof expected === 'number') return assert.ok(Math.abs(actual - expected) <= TOL, `${msg}: ${actual} vs ${expected}`);
  if (expected && typeof expected === 'object') {
    assert.deepEqual(Object.keys(actual).sort(), Object.keys(expected).sort(), msg);
    for (const k of Object.keys(expected)) close(actual[k], expected[k], `${msg}.${k}`);
    return;
  }
  assert.equal(actual, expected, msg);
}

test('parity with SPEC v1.3 LOC vectors (fixtures/ble-v1.3.json, unchanged)', () => {
  assert.equal(x25519PublicHex(K.x25519_a.private_hex), K.x25519_a.public_hex);
  assert.equal(x25519PublicHex(K.x25519_b.private_hex), K.x25519_b.public_hex);
  for (const v of V13.loc_aead_vectors) {
    const f = v.fields;
    const { key, fp } = keyFor(f.src_id, f.dst_id);
    assert.equal(key.toString('hex'), v.derived_key_hex, v.id);
    assert.equal(fp.toString('hex'), v.key_fingerprint_hex, v.id);
    const header = locHeader({ msgIdHex: f.msg_id, createdAt: f.created_at, ttlSec: f.ttl_sec, srcIdHex: f.src_id, dstIdHex: f.dst_id });
    assert.equal(header.toString('hex'), v.aad_header_hex, v.id);
    const pt = encodePlaintext({ latE7: f.lat_e7, lonE7: f.lon_e7, accuracyDm: f.accuracy_dm, seq: f.seq, flags: f.loc_flags });
    assert.equal(pt.toString('hex'), v.plaintext_hex, v.id);
    assert.equal(sealLoc({ key, header, plaintext: pt, nonce: Buffer.from(v.nonce_hex, 'hex') }).frame.toString('hex'), v.frame_hex, v.id);
  }
  for (const b of V13.bearing_math_vectors) {
    assert.ok(Math.abs(initialBearingDegrees(b.from_lat, b.from_lon, b.to_lat, b.to_lon) - b.bearing_deg) < 1e-4, b.id);
    assert.ok(Math.abs(haversineMeters(b.from_lat, b.from_lon, b.to_lat, b.to_lon) - b.distance_m) < 1e-3, b.id);
    assert.ok(Math.abs(normalizeDegrees(b.bearing_deg - b.compass_heading_deg) - b.relative_arrow_deg) < 1e-4, b.id);
  }
});

test('quantize', () => {
  for (const c of V.quantize) {
    assert.equal(quantizeE7(c.input.deg), c.expected.e7, String(c.input.deg));
    assert.equal(accuracyDm(c.input.accM), c.expected.accuracy_dm, String(c.input.accM));
  }
});

test('plaintext encode/decode', () => {
  for (const c of V.plaintext) {
    assert.equal(encodePlaintext(c.fields).toString('hex'), c.plaintext_hex, c.id);
    const d = decodePlaintext(Buffer.from(c.plaintext_hex, 'hex'));
    assert.ok(d.ok, c.id);
    assert.deepEqual(d.value, c.fields, c.id);
  }
  for (const c of V.plaintext_errors) {
    const d = decodePlaintext(Buffer.from(c.plaintext_hex, 'hex'));
    assert.deepEqual(d, { ok: false, error: c.expected_error }, c.id);
  }
});

test('AEAD frames', () => {
  for (const c of V.aead) {
    const { key, fp } = keyFor(c.src_id, c.dst_id);
    assert.equal(key.toString('hex'), c.derived_key_hex, c.id);
    assert.equal(fp.toString('hex'), c.key_fingerprint_hex, c.id);
    const frame = Buffer.from(c.frame_hex, 'hex');
    assert.equal(frame.length, RADAR3.headerLen + RADAR3.payloadLen, c.id);
    const o = openLoc({ key, frame });
    assert.ok(o.ok, c.id);
    assert.equal(o.plaintext.toString('hex'), c.plaintext_hex, c.id);
    // wrong direction key fails
    assert.equal(openLoc({ key: keyFor(c.dst_id, c.src_id).key, frame }).ok, false, c.id);
    // 1-bit flip in the header (AAD) fails
    const flipped = Buffer.from(frame);
    flipped[19] ^= 0x01;
    assert.equal(openLoc({ key, frame: flipped }).ok, false, c.id);
  }
  for (const c of V.aead_drop) {
    const o = openLoc({ key: keyFor(c.src_id, c.dst_id).key, frame: Buffer.from(c.frame_hex, 'hex') });
    assert.ok(o.ok, c.id);
    assert.deepEqual(decodePlaintext(o.plaintext), { ok: false, error: c.expected_error }, c.id);
  }
});

test('sender decisions', () => {
  for (const c of V.sender) assert.deepEqual(senderDecision(c.input), c.expected, c.id);
});

test('stop targets', () => {
  for (const c of V.stop) assert.deepEqual(stopTargets(c.input), c.expected, c.id);
});

test('receiver timelines', () => {
  for (const t of V.receiver) {
    let entry = null;
    for (const s of t.steps) {
      if (s.rx) entry = applyReceived(entry, s.rx, s.now);
      const fix = cachedFix(entry, s.now);
      const got = {
        has_fix: fix != null,
        fix: fix ? { lat: fix.lat, lon: fix.lon, accuracy_m: fix.accuracyM, rx_at: fix.rxAt } : null,
        answer_req: entry?.reqUntil != null && s.now < entry.reqUntil,
      };
      assert.deepEqual(got, s.expected, `${t.id}@${s.now}`);
    }
  }
});

test('radar plot', () => {
  for (const c of V.plot) close(radarPlot(c.input), c.expected, c.id);
});

test('r5 gps precision rule (combined accuracy, 1x / 2x)', () => {
  for (const c of V.gps_precision) {
    const { selfAcc, peerAcc, dist } = c.input;
    assert.equal(gpsPrecision(selfAcc, peerAcc, dist), c.expected, JSON.stringify(c.input));
  }
  assert.equal(gpsPrecision(10, 10, 20), 'none');
  assert.equal(gpsPrecision(10, 10, 30), 'approximate');
  assert.equal(gpsPrecision(10, 10, 41), 'precise');
  assert.equal(gpsPrecision(5, Number.NaN, 100), 'none');
});

test('privacy invariants of the reference model', () => {
  // A REQ-only frame never carries coordinates.
  const base = { now: 1, appForeground: true, backgroundLocation: false, friendHasKey: true, friendSeenAgo: 1, lastTxAt: null, ownFix: { age: 0, accuracyM: 3 } };
  const d = senderDecision({ ...base, sharingEnabled: false, radarOpen: true, reqUntil: null });
  assert.deepEqual(d, { send: true, flags: RADAR3.flagReq | RADAR3.flagNoFix, coords: false, intervalSec: 5 });
  // Sharing OFF never answers a REQ and never sends on proximity.
  assert.equal(senderDecision({ ...base, sharingEnabled: false, radarOpen: false, reqUntil: 20 }).send, false);
  assert.equal(senderDecision({ ...base, sharingEnabled: false, radarOpen: false, reqUntil: null }).send, false);
});
