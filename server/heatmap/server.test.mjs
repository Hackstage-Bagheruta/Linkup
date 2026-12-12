import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import {
  HEAT_CONSTANTS,
  decodeHeatmapFrame,
  keyFromSeed,
  signUplink,
} from '../../core/heatmap/heatmap.mjs';
import { createHeatServer, DEMO_SIGNING_SEED_HEX } from './server.mjs';

const T0 = 1_797_100_000;

function makeBody(ts, mid = '0123456789abcdef') {
  return {
    v: 1,
    mid,
    ts,
    n: crypto.randomBytes(12).toString('base64url'),
    c: crypto.randomBytes(32).toString('base64url'),
  };
}

test('HEAT-1 reference server', async (t) => {
  let clock = T0;
  const org = keyFromSeed(DEMO_SIGNING_SEED_HEX);
  const install = keyFromSeed('11'.repeat(32));
  const heat = createHeatServer({
    port: 0,
    now: () => clock,
    nowMs: () => clock * 1000,
    organizerToken: 'test-token',
    log: () => {},
  });
  const { port } = await heat.start();
  const base = `http://127.0.0.1:${port}`;
  t.after(() => heat.server.close());

  const post = (path, body) =>
    fetch(base + path, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(body),
    });

  await t.test('health', async () => {
    const res = await fetch(base + '/health');
    assert.equal(res.status, 200);
    assert.equal((await res.json()).zone_count, 32);
  });

  await t.test('POST /crowd accepts a signed uplink, then rate-limits it', async () => {
    const uplink = signUplink({
      zone_id: 0,
      level: 2,
      people_range_bucket: 2,
      window_end: clock,
      privateKey: install.privateKey,
      publicKey: install.publicKey,
    });
    const first = await post('/crowd', uplink);
    assert.equal(first.status, 204);
    const second = await post('/crowd', uplink);
    assert.equal(second.status, 429, 'one accepted report per install per 60 s');
  });

  await t.test('POST /crowd rejects a bad signature', async () => {
    const uplink = signUplink({
      zone_id: 1,
      level: 1,
      people_range_bucket: 1,
      window_end: clock,
      privateKey: install.privateKey,
      publicKey: install.publicKey,
    });
    uplink.sig = uplink.sig.replace(/.$/, (ch) => (ch === '0' ? '1' : '0'));
    const res = await post('/crowd', uplink);
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'bad_signature');
  });

  await t.test('POST /organizer requires the env token and wins in the snapshot', async () => {
    const body = { zone_id: 3, level: 4, updated_at: clock };
    let res = await post('/organizer', body);
    assert.equal(res.status, 403);

    res = await fetch(`${base}/organizer`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: 'Bearer test-token' },
      body: JSON.stringify(body),
    });
    assert.equal(res.status, 204);

    clock += HEAT_CONSTANTS.reemitSec; // next GET builds a fresh signed snapshot
    res = await fetch(`${base}/heatmap`);
    const json = await res.json();
    const decoded = decodeHeatmapFrame(json.frame_hex, new Map([[1, org.publicKey]]), { nowSec: clock });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.levels[3], 4, 'fresh organizer level wins');
  });

  await t.test('GET /heatmap returns a verifiable signed HEATMAP frame', async () => {
    const res = await fetch(base + '/heatmap');
    assert.equal(res.status, 200);
    const json = await res.json();
    assert.equal(json.zone_count, 32);
    assert.equal(json.ttl_sec, HEAT_CONSTANTS.ttlSec);
    assert.equal(json.reemit_sec, HEAT_CONSTANTS.reemitSec);
    assert.equal(Buffer.from(json.frame_hex, 'hex').toString('base64'), json.frame_b64);

    const decoded = decodeHeatmapFrame(json.frame_hex, new Map([[1, org.publicKey]]), { nowSec: clock });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.zoneCount, 32);
    assert.equal(decoded.frame.kind, HEAT_CONSTANTS.kindHeatmap);
    assert.equal(decoded.frame.ttlSec, HEAT_CONSTANTS.ttlSec);
    assert.equal(decoded.frame.levels.length, 32);
  });

  await t.test('NET-LOC mailbox PUT/GET round-trip, latest wins, TTL 120 s', async () => {
    const mailbox = 'ab'.repeat(16);
    const first = makeBody(clock);
    let res = await fetch(`${base}/loc/${mailbox}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(first),
    });
    assert.equal(res.status, 204);

    res = await fetch(`${base}/loc/${mailbox}`);
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), first);

    const second = makeBody(clock, 'fedcba9876543210');
    res = await fetch(`${base}/loc/${mailbox}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(second),
    });
    assert.equal(res.status, 204);
    res = await fetch(`${base}/loc/${mailbox}`);
    assert.deepEqual(await res.json(), second, 'only the latest body per mailbox');

    clock += 121; // beyond the 120 s TTL
    res = await fetch(`${base}/loc/${mailbox}`);
    assert.equal(res.status, 404);
    clock -= 121;
  });

  await t.test('NET-LOC rejects malformed bodies and paths', async () => {
    let res = await fetch(`${base}/loc/${'cd'.repeat(16)}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ v: 1, mid: 'x', ts: clock, n: '', c: '' }),
    });
    assert.equal(res.status, 400);

    res = await fetch(`${base}/loc/not-a-mailbox`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(makeBody(clock)),
    });
    assert.equal(res.status, 404);
  });
});
