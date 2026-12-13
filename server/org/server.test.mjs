import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  CATEGORIES,
  REPORT_CONSTANTS,
  category,
  buildReportFrame,
  buildVoteFrame,
  buildResolveFrame,
  decodeFrame,
  signedBytes,
  srcIdFor,
  voteTtlSec,
} from '../../core/reports/report.mjs';
import { keyFromSeed } from '../../core/reports/report.mjs';
import { buildAlertFrame, verifyAnnouncementFrame, verifyFrame, verifyStageUpdateFrame } from '../org/announce.mjs';
import {
  ORG_CONSTANTS,
  createOrgServer,
  enrollContractSignedBytes,
  enrollSignedBytes,
  enrollTimedSignedBytes,
} from '../org/server.mjs';
import { FRAME_DECODE_REASONS, e6ToDegString, frameRejectionCode } from '../org/reports.mjs';
// ORG-KEYS: the public key ring module (GET /org/v1/keys).
import {
  DEBUG_BUNDLED_DEMO_KEY,
  assertPublicKeyShape,
  keyCollisions,
  keyRecord,
  keysResponse,
  parseRetiredKeys,
} from '../org/keys.mjs';
import { all } from '../org/db.mjs';
import { keyFromSeed as heatKeyFromSeed, buildHeatmapFrame } from '../../core/heatmap/heatmap.mjs';
import { pointInPolygon } from '../../core/heatmap/heatmap.mjs';

const DEMO_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const DEMO_PK = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
const T0 = 1_797_100_000;

const hex = (buf) => Buffer.from(buf).toString('hex');

const HEAT_ZONES_DOC = JSON.parse(fs.readFileSync(new URL('../../fixtures/map/heat_zones.json', import.meta.url), 'utf8'));

/** A REAL signed HEATMAP frame (SPEC §7.1) so /org/v1/heat can derive zones[] from it. */
function heatFrameHex(snapshotAt) {
  const zoneCount = HEAT_ZONES_DOC.zone_count ?? (HEAT_ZONES_DOC.zones ?? []).length;
  const { privateKey, publicKey } = heatKeyFromSeed(DEMO_SEED);
  const levels = Array.from({ length: zoneCount }, (_, i) => (i % 4) + 1);
  return Buffer.from(buildHeatmapFrame({
    keyId: 1, privateKey, publicKey, msgId: crypto.randomBytes(8), snapshotAt, levels,
  })).toString('hex');
}

/** LOW-6 REPORT frame from a phone key (LOW-6b/c build exactly this). */
function reportFrame(seedHex, { category: cat, lat, lon, createdAt, msgIdHex }) {
  return Buffer.from(buildReportFrame({ seedHex, msgIdHex, createdAt, category: cat, lat, lon })).toString('hex');
}

/** LOW-6 VOTE frame. */
function voteFrame(seedHex, { reportIdHex, yes, createdAt, msgIdHex, reportExpiresAt }) {
  return Buffer.from(buildVoteFrame({
    seedHex, msgIdHex, createdAt, yes: yes ? 1 : 0, reportIdHex,
    ttlSec: voteTtlSec(reportExpiresAt ?? createdAt + 600, createdAt),
  })).toString('hex');
}

/**
 * An install key that can enroll (spec v2 §5.0): the SAME key signs the enroll proof and every frame
 * the install originates, because the bearer token IS the install pubkey and a frame is bound to the
 * install that owns it. Pass [seedHex] to pin the key (the frame helpers then sign with the same seed).
 */
function makeDevice(seedHex = crypto.randomBytes(32).toString('hex')) {
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const pk = Buffer.from(publicKey).toString('hex');
  return {
    seedHex,
    pk,
    signEnroll() {
      return hex(crypto.sign(null, enrollSignedBytes(pk), privateKey));
    },
    sign(payload) {
      return hex(crypto.sign(null, payload, privateKey));
    },
  };
}

async function boot(t, {
  dbPath = ':memory:',
  // ORG-KEYS: a rotation test needs to boot the SAME database under a different signing key.
  signingSeedHex = DEMO_SEED,
  signingKeyId = 1,
  retiredKeys = null,
  now: startClock = T0,
} = {}) {
  let clock = startClock;
  const app = createOrgServer({
    port: 0,
    dbPath,
    signingSeedHex,
    signingKeyId,
    retiredKeys,
    deskToken: 'test-bootstrap-lead-token-0123456789',
    now: () => clock,
    log: () => {},
    heatProxy: {
      get: async () => ({
        ok: true,
        body: { frame_hex: heatFrameHex(clock), zone_count: HEAT_ZONES_DOC.zone_count ?? (HEAT_ZONES_DOC.zones ?? []).length, cached: true },
        cached: true,
      }),
      status: () => ({ baseUrl: 'stub' }),
    },
  });
  const { port } = await app.start();
  t.after(() => {
    app.server.close();
    app.close();
  });
  const base = `http://127.0.0.1:${port}`;
  const call = async (method, p, { body, token } = {}) => {
    const res = await fetch(base + p, {
      method,
      headers: {
        ...(body === undefined ? {} : { 'content-type': 'application/json' }),
        ...(token ? { authorization: `Bearer ${token}` } : {}),
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const text = await res.text();
    let json = null;
    try { json = text ? JSON.parse(text) : null; } catch { json = text; }
    return { status: res.status, headers: res.headers, json };
  };
  const advance = (sec) => { clock += sec; };
  const nowSec = () => clock;
  return { app, base, call, advance, nowSec, leadToken: 'test-bootstrap-lead-token-0123456789' };
}

/** Enroll a device and return {token, pk, api}. */
async function enrollDevice(ctx, device) {
  const res = await ctx.call('POST', '/device/v1/enroll', {
    body: { install_pubkey: device.pk, sig: device.signEnroll() },
  });
  assert.equal(res.status, 201, JSON.stringify(res.json));
  assert.equal(res.json.enrolled, true);
  assert.equal(res.json.install_pubkey, device.pk);
  // spec v2 §5.0 [RULED]: the bearer token IS the install pubkey hex — no opaque token is minted.
  return device.pk;
}

/** Enroll (idempotently) the install that owns [seedHex] and return its bearer. */
async function bearerFor(ctx, seedHex) {
  return enrollDevice(ctx, makeDevice(seedHex));
}

test('ORG-BACKEND: auth, roles, validation, LOW-6 thresholds, isolation, persistence', async (t) => {
  const ctx = await boot(t);

  await t.test('auth: no token / bad token / wrong role', async () => {
    assert.equal((await ctx.call('GET', '/org/v1/reports')).status, 401);
    assert.equal((await ctx.call('GET', '/org/v1/reports', { token: 'x'.repeat(40) })).status, 401);

    const lead = await ctx.call('POST', '/org/v1/session', { body: { user: 'nobody', pass: 'wrong' } });
    assert.equal(lead.status, 401);

    // bootstrap lead creates an organizer account (lead-only endpoint)
    const created = await ctx.call('POST', '/org/v1/users', {
      token: ctx.leadToken,
      body: { username: 'desk1', password: 'organizer-password-1', role: 'organizer' },
    });
    assert.equal(created.status, 204);
    const login = await ctx.call('POST', '/org/v1/session', { body: { user: 'desk1', pass: 'organizer-password-1' } });
    assert.equal(login.status, 200);
    assert.equal(login.json.role, 'organizer');
    assert.equal(typeof login.json.expires_ts, 'number');
    assert.match(login.json.token, /^[0-9a-f]{64}$/, 'opaque 32-byte hex bearer token (msg 7313)');

    // an organizer may NOT create users (lead only)
    const forbidden = await ctx.call('POST', '/org/v1/users', {
      token: login.json.token,
      body: { username: 'desk2', password: 'organizer-password-2', role: 'organizer' },
    });
    assert.equal(forbidden.status, 403);
    assert.equal((await ctx.call('GET', '/org/v1/reports', { token: login.json.token })).status, 200);
  });

  await t.test('device enrollment: 55-byte preimage signed by the install key, bearer IS the pubkey', async () => {
    const dev = makeDevice();
    assert.equal(enrollSignedBytes(dev.pk).length, 55, 'domain(23) || pubkey(32) = 55 bytes');
    assert.equal(
      enrollSignedBytes(dev.pk).subarray(0, 23).toString('ascii'),
      'linkup-device-enroll-v1',
      'the 23-byte ASCII domain separates enroll from every other signature in the product',
    );

    const bad = await ctx.call('POST', '/device/v1/enroll', {
      body: { install_pubkey: dev.pk, sig: '00'.repeat(64) },
    });
    assert.equal(bad.status, 401);
    assert.equal(bad.json.error, 'bad_signature');

    // a proof over the pubkey with no domain separation must never enroll
    const noDomain = await ctx.call('POST', '/device/v1/enroll', {
      body: { install_pubkey: dev.pk, sig: dev.sign(Buffer.from(dev.pk, 'hex')) },
    });
    assert.equal(noDomain.status, 401);
    assert.equal(noDomain.json.error, 'bad_signature');

    // a legacy timestamped preimage is not the RULED one either
    const legacy = await ctx.call('POST', '/device/v1/enroll', {
      body: {
        install_pubkey: dev.pk,
        sig: dev.sign(Buffer.concat([
          Buffer.from('linkup-org-enroll-v1', 'ascii'),
          Buffer.from([0, 0, 0, 0]),
          Buffer.from(dev.pk, 'hex'),
        ])),
      },
    });
    assert.equal(legacy.status, 401);
    assert.equal(legacy.json.error, 'bad_signature');

    assert.equal((await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: 'ZZ'.repeat(32), sig: '00'.repeat(64) } })).json.error, 'invalid_install_pubkey');
    assert.equal((await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: dev.pk, sig: '00'.repeat(63) } })).json.error, 'invalid_signature');

    const ok = await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: dev.pk, sig: dev.signEnroll() } });
    assert.equal(ok.status, 201);
    assert.equal(ok.json.enrolled, true);
    assert.equal(ok.json.install_pubkey, dev.pk);
    // re-enrolling the same key is harmless and answers the same body
    const again = await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: dev.pk, sig: dev.signEnroll() } });
    assert.equal(again.status, 201);
    assert.equal(again.json.install_pubkey, dev.pk);
    // the bearer IS the pubkey hex: it never expires and is the only device credential
    assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: dev.pk })).status, 200);
    assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: crypto.randomBytes(32).toString('hex') })).status, 401);
  });

  /**
   * ORG-BACKEND-ENROLL-TOKEN (P1, msg 31c6f284). The frozen preimage is
   *   'linkup-org-enroll-v1'(20) || ts uint32 BE(4) || install_pubkey(32) = 56 bytes,
   * `ts` is validated INSIDE ±300 s BEFORE the signature (so a wrong preimage reads
   * `ts_out_of_range`, not `bad_signature`), and the bearer that comes back IS the pubkey hex:
   * no opaque secret, nothing stored, nothing that can expire mid-event. The v1.2 55-byte form and
   * opaque tokens minted by older builds keep working so a deployed phone is not locked out.
   */
  await t.test('enroll token (P1): 56-byte timed preimage rejected/ accepted by ts, pubkey is the bearer', async () => {
    const dev = makeDevice();
    const preimage = enrollTimedSignedBytes(T0, dev.pk);
    assert.equal(preimage.length, 56, 'domain(20) || ts(4) || pubkey(32)');
    assert.equal(preimage.subarray(0, 20).toString('ascii'), 'linkup-org-enroll-v1');
    assert.equal(preimage.readUInt32BE(20), T0, 'the timestamp is big-endian at offset 20');
    assert.equal(preimage.subarray(24).toString('hex'), dev.pk, 'the pubkey is the last 32 bytes');

    // The introspection surface deployment tooling reads (tools/e2e/platform_rehearsal.mjs SEED-1):
    // ORG_CONSTANTS.enrollDomain + enrollSignedBytes(ts, pubkey) must describe the RULED 56-byte
    // shape. enrollSignedBytes keeps the one-argument 55-byte bridge form for older callers.
    assert.equal(ORG_CONSTANTS.enrollDomain, 'linkup-org-enroll-v1');
    assert.equal(ORG_CONSTANTS.enrollPreimageBytes, 56);
    assert.equal(ORG_CONSTANTS.enrollDomain.length + 4 + 32, 56);
    assert.deepEqual(enrollSignedBytes(T0, dev.pk), preimage, 'enrollSignedBytes(ts, pubkey) is the timed form');
    assert.deepEqual(enrollSignedBytes(dev.pk), enrollContractSignedBytes(dev.pk), 'enrollSignedBytes(pubkey) is the 55-byte bridge');

    // no ts at all -> the 55-byte contract form is the one that can verify
    const noTs = await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: dev.pk, sig: dev.signEnroll() } });
    assert.equal(noTs.status, 201);
    assert.equal(noTs.json.device_token, dev.pk, 'the token IS the install pubkey hex');
    assert.equal(noTs.json.token_kind, 'install_pubkey');
    // no `token` key: its presence is how SEED-2 (and the frozen §5.0 answer) reads "an opaque
    // credential was minted". The bearer is the pubkey, and device_token carries the same value.
    assert.equal('token' in noTs.json, false, 'the 201 never mints a token-shaped credential');
    assert.equal(noTs.json.expires_at, undefined, 'the pubkey bearer never expires: no expiry is minted');

    // the RULED 56-byte form, ts fresh -> 201 and the bearer works on a device route
    const dev2 = makeDevice();
    const nowTs = ctx.nowSec();
    const timed = await ctx.call('POST', '/device/v1/enroll', {
      body: { install_pubkey: dev2.pk, ts: nowTs, sig: dev2.sign(enrollTimedSignedBytes(nowTs, dev2.pk)) },
    });
    assert.equal(timed.status, 201, JSON.stringify(timed.json));
    assert.equal(timed.json.device_token, dev2.pk);
    assert.equal(timed.json.install_pubkey, dev2.pk);
    assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: dev2.pk })).status, 200);

    // ts is checked BEFORE the signature: a VALID 55-byte proof plus a stale ts is ts_out_of_range,
    // which is precisely the diagnostic the platform rehearsal's seed step needs.
    for (const ts of [nowTs - 301, nowTs + 301]) {
      const stale = await ctx.call('POST', '/device/v1/enroll', {
        body: { install_pubkey: makeDevice().pk, ts, sig: crypto.randomBytes(64).toString('hex') },
      });
      assert.equal(stale.status, 400);
      assert.equal(stale.json.error, 'ts_out_of_range', `ts=${ts} is outside ±300 s`);
    }
    const staleTimedKey = makeDevice();
    const staleButWellSigned = await ctx.call('POST', '/device/v1/enroll', {
      body: { install_pubkey: staleTimedKey.pk, ts: nowTs - 301, sig: staleTimedKey.signEnroll() },
    });
    assert.equal(staleButWellSigned.status, 400, 'a correct 55-byte signature does not rescue a stale ts');
    assert.equal(staleButWellSigned.json.error, 'ts_out_of_range');
    assert.equal((await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: staleTimedKey.pk, ts: 'soon', sig: staleTimedKey.signEnroll() } })).json.error, 'ts_out_of_range');
  });

  await t.test('enroll token (P1): opaque tokens minted by older builds still authenticate', async () => {
    const seed = '33'.repeat(32);
    const dev = makeDevice(seed);
    assert.equal((await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: dev.pk, sig: dev.signEnroll() } })).status, 201);

    const opaque = crypto.randomBytes(32).toString('hex');
    const tokenHash = crypto.createHash('sha256').update(opaque).digest('hex');
    const insert = (expiresAt, revoked = 0) => ctx.app.db.prepare(
      'INSERT OR REPLACE INTO device_tokens (token_hash, install_pk, created_at, expires_at, revoked) VALUES (?, ?, ?, ?, ?)',
    ).run(tokenHash, dev.pk, ctx.nowSec(), expiresAt, revoked);

    // live legacy token: accepted, and it acts AS that install (frames signed by its key pass)
    insert(ctx.nowSec() + 3600);
    const feed = await ctx.call('GET', '/device/v1/reports/active', { token: opaque });
    assert.equal(feed.status, 200, 'a legacy opaque bearer is honoured');
    const msgId = crypto.randomBytes(8).toString('hex');
    const frame = reportFrame(seed, { category: 1, lat: 43.96586, lon: 28.64225, createdAt: ctx.nowSec(), msgIdHex: msgId });
    const posted = await ctx.call('POST', '/device/v1/frames', { token: opaque, body: { frame } });
    assert.equal(posted.status, 200, JSON.stringify(posted.json));
    assert.equal(posted.json.accepted, true);

    // expired legacy token -> the documented 401, and the pubkey bearer is still the fallback
    insert(ctx.nowSec() - 1);
    const expired = await ctx.call('GET', '/device/v1/reports/active', { token: opaque });
    assert.equal(expired.status, 401);
    assert.equal(expired.json.error, 'unauthorized');
    assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: dev.pk })).status, 200, 'the pubkey bearer never expires');

    // revoked legacy token -> 401 as well
    insert(ctx.nowSec() + 3600, 1);
    assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: opaque })).status, 401);
  });

  await t.test('frames: a LOW-6 REPORT frame is accepted, idempotent, validated by the decoder', async () => {
    // spec v2 §5.1 + msg 1d93e33b: a frame is bound to the install that owns it, so the key that
    // signs the frame is the key that enrolled (and the bearer IS that pubkey).
    const seed = '11'.repeat(32);
    const token = await bearerFor(ctx, seed);
    const msgId = crypto.randomBytes(8).toString('hex');
    const frame = reportFrame(seed, { category: 1, lat: 43.96586, lon: 28.64225, createdAt: ctx.nowSec(), msgIdHex: msgId });

    const first = await ctx.call('POST', '/device/v1/frames', { token, body: { frame } });
    assert.equal(first.status, 200, JSON.stringify(first.json));
    assert.equal(first.json.accepted, true);
    assert.equal(first.json.msg_id, msgId);

    const again = await ctx.call('POST', '/device/v1/frames', { token, body: { frame } });
    assert.equal(again.json.duplicate, true, 'idempotent by msg_id');

    // tampered frame -> the ONE decoder rejects it
    const tampered = frame.slice(0, -2) + (frame.endsWith('00') ? '01' : '00');
    const bad = await ctx.call('POST', '/device/v1/frames', { token, body: { frame: tampered } });
    assert.equal(bad.status, 400);
    // §4 (ruling D3): the 400 carries the LOW-6 validator's OWN word, not a server-side `bad_*`
    // spelling and not a blanket `frame_hex_invalid`. The oracle is core/reports decodeFrame itself.
    assert.equal(bad.json.error, 'signature', 'a tampered signature answers 400 signature');
    assert.equal(bad.json.error, decodeFrame(tampered, ctx.app.orgKeys).reason, 'verbatim from the decoder');

    // a phone can never inject an organizer RESOLVE frame
    const resolveFrame = buildResolveFrame({ orgSeedHex: DEMO_SEED, keyId: 1, msgIdHex: crypto.randomBytes(8).toString('hex'), createdAt: ctx.nowSec(), reportIdHex: msgId });
    const forged = await ctx.call('POST', '/device/v1/frames', {
      token, body: { frame: Buffer.from(resolveFrame).toString('hex') },
    });
    assert.equal(forged.status, 403);
    assert.equal(forged.json.error, 'resolve_not_allowed');
  });

  /**
   * D3 [RULED]: one shared vocabulary end to end. The server may not translate the LOW-6 decoder's
   * words (`signature`, `src_id`, `out_of_bounds`, `category`, `payload_len`, `ttl`,
   * `payload_version`, `unknown_kind`, …) into `bad_*` spellings, and `frame_hex_invalid` is only
   * for a string that is not lowercase hex of the right length. The constant that lists the words
   * must stay identical to the decoder's own, or a client sees a code nobody documented.
   */
  await t.test('frame errors (D3): core decode names verbatim, frame_hex_invalid only for hex/length', async () => {
    const seed = '44'.repeat(32);
    const token = await bearerFor(ctx, seed);
    const msgId = crypto.randomBytes(8).toString('hex');
    const good = reportFrame(seed, { category: 1, lat: 43.96586, lon: 28.64225, createdAt: ctx.nowSec(), msgIdHex: msgId });

    // not lowercase hex, uppercase hex, odd length -> frame_hex_invalid (a string problem, not a frame)
    for (const frame of ['zzzz', good.toUpperCase(), good.slice(0, 3)]) {
      const res = await ctx.call('POST', '/device/v1/frames', { token, body: { frame } });
      assert.equal(res.status, 400, frame.slice(0, 8));
      assert.equal(res.json.error, 'frame_hex_invalid', `"${frame.slice(0, 8)}…" is not hex of the right length`);
    }

    // a well-formed hex frame that the decoder rejects -> the decoder's word, verbatim
    const tampered = good.slice(0, -2) + (good.endsWith('00') ? '01' : '00');
    const res = await ctx.call('POST', '/device/v1/frames', { token, body: { frame: tampered } });
    assert.equal(res.json.error, 'signature');
    assert.equal('reason' in res.json, false, 'no second spelling when error already IS the reason');

    // the shared constant is the decoder's set, not a parallel one: compare against core's source
    const coreSrc = fs.readFileSync(new URL('../../core/reports/report.mjs', import.meta.url), 'utf8');
    const coreReasons = new Set([...coreSrc.matchAll(/reason: '([a-z_]+)'/g)].map((m) => m[1]));
    const mine = new Set(FRAME_DECODE_REASONS);
    for (const reason of coreReasons) {
      assert.ok(mine.has(reason), `core reason "${reason}" is missing from FRAME_DECODE_REASONS`);
    }
    for (const reason of mine) {
      assert.ok(coreReasons.has(reason), `FRAME_DECODE_REASONS carries "${reason}", which core never emits`);
    }
    assert.equal(frameRejectionCode('signature'), 'signature');
    assert.equal(frameRejectionCode('out_of_bounds'), 'out_of_bounds');
    assert.equal(frameRejectionCode('length'), 'frame_hex_invalid');
    assert.equal(frameRejectionCode('frame_hex'), 'frame_hex_invalid');
    assert.equal(frameRejectionCode('bad_signature'), 'frame_hex_invalid', 'an unknown word never leaks out: §4 is a closed set');
  });

  await t.test('frames: 1e-6 GPS from the frame, no free text anywhere in the desk DTO', async () => {
    const seed = '22'.repeat(32);
    const msgId = crypto.randomBytes(8).toString('hex');
    const frame = reportFrame(seed, { category: 7, lat: 43.965863, lon: 28.642251, createdAt: ctx.nowSec(), msgIdHex: msgId });
    const res = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, seed), body: { frame },
    });
    assert.equal(res.status, 200);

    const desk = await ctx.call('GET', '/org/v1/reports', { token: ctx.leadToken });
    const dto = desk.json.reports.find((r) => r.report_id === msgId);
    assert.equal(dto.lat, '43.965863');
    assert.equal(dto.lon, '28.642251');
    assert.equal(typeof dto.lat, 'string', '6-dp strings, per the ruling');
    assert.equal(e6ToDegString(43965863), '43.965863');
    assert.equal('note' in dto, false);
    assert.equal('photo' in dto, false);
    assert.equal('severity' in dto, false);
  });

  await t.test('frame feed: GET /device/v1/reports/active returns aggregates + frames, no per-device leak', async () => {
    const seed = '33'.repeat(32);
    const msgId = crypto.randomBytes(8).toString('hex');
    const frame = reportFrame(seed, { category: 2, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: msgId });
    assert.equal((await ctx.call('POST', '/device/v1/frames', { token: await bearerFor(ctx, seed), body: { frame } })).status, 200);

    const feed = await ctx.call('GET', '/device/v1/reports/active', { token: await enrollDevice(ctx, makeDevice()) });
    assert.equal(feed.status, 200);
    assert.equal(typeof feed.json.server_time, 'number');
    const row = feed.json.reports.find((r) => r.report_id === msgId);
    assert.deepEqual(Object.keys(row).sort(), ['category', 'created_at', 'expires_at', 'lat', 'lon', 'no', 'report_id', 'status', 'yes']);
    assert.equal(row.lat, '43.960000');
    assert.ok(feed.json.frames.includes(frame), 'the exact REPORT frame is served back for relay');

    // unauthenticated access is refused
    assert.equal((await ctx.call('GET', '/device/v1/reports/active')).status, 401);
    assert.equal((await ctx.call('GET', '/device/v1/reports/active?since=-1', { token: await enrollDevice(ctx, makeDevice()) })).status, 400);
  });

  await t.test('thresholds: escalated exactly AT the LOW-6 threshold, never before (3 / 10 / 25)', async () => {
    let seedCounter = 0x40;
    const nextSeed = () => (seedCounter++).toString(16).padStart(2, '0').repeat(32);

    for (const code of [1, 0, 7]) {
      const cat = category(code);
      const reportSeed = nextSeed();
      const msgId = crypto.randomBytes(8).toString('hex');
      const reportHex = reportFrame(reportSeed, { category: code, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: msgId });
      const created = await ctx.call('POST', '/device/v1/frames', { token: await bearerFor(ctx, reportSeed), body: { frame: reportHex } });
      assert.equal(created.status, 200, JSON.stringify(created.json));

      let desk = await ctx.call('GET', '/org/v1/reports', { token: ctx.leadToken });
      const fresh = desk.json.reports.find((r) => r.report_id === msgId);
      assert.equal(fresh.state, 'active', 'state is the LOW-6 lifecycle');
      assert.equal(fresh.status, 'new', 'status is the organizer workflow');

      for (let i = 0; i < cat.threshold; i += 1) {
        const voterSeed = nextSeed();
        const voteHex = voteFrame(voterSeed, { reportIdHex: msgId, yes: true, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') });
        const res = await ctx.call('POST', '/device/v1/frames', { token: await bearerFor(ctx, voterSeed), body: { frame: voteHex } });
        assert.equal(res.status, 200, JSON.stringify(res.json));
        assert.equal(res.json.yes, i + 1);
        const expected = i + 1 >= cat.threshold ? 'escalated' : 'active';
        assert.equal(res.json.status, expected, `${cat.id}: ${i + 1}/${cat.threshold} -> ${expected}`);
      }

      desk = await ctx.call('GET', '/org/v1/reports', { token: ctx.leadToken });
      const dto = desk.json.reports.find((r) => r.report_id === msgId);
      assert.equal(dto.state, 'escalated', 'the lifecycle is escalated at the threshold');
      assert.equal(dto.status, 'new', 'nobody has picked it up: workflow stays new (the escalated->new confusion this split kills)');
      assert.equal(dto.yes, cat.threshold);
      assert.equal(dto.votes_to_threshold, 0);
      assert.equal(dto.threshold, cat.threshold);
      assert.equal(dto.category_name, cat.id);
    }
  });

  await t.test('votes: dedup per device, own-report refusal, No > Yes expires, TTL expires', async () => {
    let seedCounter = 0x80;
    const nextSeed = () => (seedCounter++).toString(16).padStart(2, '0').repeat(32);

    const reportSeed = nextSeed();
    const msgId = crypto.randomBytes(8).toString('hex');
    await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, reportSeed),
      body: { frame: reportFrame(reportSeed, { category: 3, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: msgId }) },
    });

    // the reporter's own vote is refused (same src_id)
    const ownVote = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, reportSeed),
      body: { frame: voteFrame(reportSeed, { reportIdHex: msgId, yes: true, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(ownVote.status, 409);
    assert.equal(ownVote.json.error, 'own_report');

    // one vote per voter: the same voter's second frame is not counted again
    const voterSeed = nextSeed();
    const v1 = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, voterSeed),
      body: { frame: voteFrame(voterSeed, { reportIdHex: msgId, yes: true, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(v1.json.yes, 1);
    const v2 = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, voterSeed),
      body: { frame: voteFrame(voterSeed, { reportIdHex: msgId, yes: true, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(v2.json.yes, 1, 'same voter, same answer: no double count');
    assert.equal(v2.json.counted, false);

    // No > Yes + 1 auto-expires the report
    for (let i = 0; i < 3; i += 1) {
      const noSeed = nextSeed();
      const noVote = await ctx.call('POST', '/device/v1/frames', {
        token: await bearerFor(ctx, noSeed),
        body: { frame: voteFrame(noSeed, { reportIdHex: msgId, yes: false, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
      });
      assert.equal(noVote.status, 200);
    }
    const desk = await ctx.call('GET', '/org/v1/reports', { token: ctx.leadToken });
    assert.equal(desk.json.reports.find((r) => r.report_id === msgId).state, 'expired');

    // TTL: long_queue expires at its own category TTL (1800 s), and votes after that are refused
    const ttlMsgId = crypto.randomBytes(8).toString('hex');
    const ttlReportSeed = nextSeed();
    await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, ttlReportSeed),
      body: { frame: reportFrame(ttlReportSeed, { category: 9, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: ttlMsgId }) },
    });
    ctx.advance(category(9).ttlSec + 5);
    const lateVoterSeed = nextSeed();
    const afterTtl = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, lateVoterSeed),
      body: { frame: voteFrame(lateVoterSeed, { reportIdHex: ttlMsgId, yes: true, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(afterTtl.status, 409);
    assert.equal(afterTtl.json.error, 'expired');
  });

  await t.test('PATCH resolve emits a LOW-6 RESOLVE frame that verifies with the org key', async () => {
    const id = crypto.randomBytes(8).toString('hex');
    const created = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, '55'.repeat(32)),
      body: { frame: reportFrame('55'.repeat(32), { category: 5, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: id }) },
    });
    assert.equal(created.status, 200, JSON.stringify(created.json));

    assert.equal((await ctx.call('PATCH', `/org/v1/reports/${id}`, { token: ctx.leadToken, body: { action: 'nope' } })).status, 400);
    assert.equal((await ctx.call('PATCH', `/org/v1/reports/${'ff'.repeat(8)}`, { token: ctx.leadToken, body: { action: 'resolve' } })).status, 404);

    const res = await ctx.call('PATCH', `/org/v1/reports/${id}`, { token: ctx.leadToken, body: { action: 'resolve' } });
    assert.equal(res.status, 200);
    assert.equal(res.json.resolution_kind, REPORT_CONSTANTS.kindResolve);
    const decoded = verifyFrame(res.json.resolution_frame_hex, { 1: DEMO_PK });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.kind, 'resolve');
    assert.equal(decoded.reportId, id);

    const desk = await ctx.call('GET', '/org/v1/reports', { token: ctx.leadToken });
    const resolvedRow = desk.json.reports.find((r) => r.report_id === id);
    assert.equal(resolvedRow.state, 'resolved');
    assert.equal(resolvedRow.status, 'resolved', 'the desk action and the lifecycle agree after the RESOLVE frame');

    // no more votes on a resolved report
    const v = await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, '66'.repeat(32)),
      body: { frame: voteFrame('66'.repeat(32), { reportIdHex: id, yes: true, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(v.status, 409);
    assert.equal(v.json.error, 'already_resolved');
  });

  await t.test('stage update: signed BCAST that verifies, and devices can fetch it', async () => {
    const res = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { type: 'stage_update', stage: 'Main', act: 'Band Name', next: 'Other Band', queue_min: 12, crowd: 3 },
    });
    assert.equal(res.status, 201);
    const decoded = verifyStageUpdateFrame(res.json.frame_hex, { 1: DEMO_PK });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.kind, 'stage', 'STAGE_UPDATE is BCAST kind 0x02');
    assert.equal(decoded.keyId, 1);
    assert.deepEqual(JSON.parse(decoded.text), { stage: 'Main', act: 'Band Name', next: 'Other Band', queue_min: 12, crowd: 3 });

    // a stage body with an out-of-range crowd level is refused (validated before signing)
    const bad = await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { stage: 'Main', act: 'x', crowd: 9 } });
    assert.equal(bad.status, 400);
    assert.equal(bad.json.error, 'invalid_crowd');

    const feed = await ctx.call('GET', '/device/v1/announcements', { token: await enrollDevice(ctx, makeDevice()) });
    assert.equal(feed.status, 200);
    assert.ok(feed.json.announcements.some((a) => a.id === res.json.id));
  });

  await t.test('heat proxy: reachable with a desk token, never blocks', async () => {
    assert.equal((await ctx.call('GET', '/org/v1/heat')).status, 401);
    const res = await ctx.call('GET', '/org/v1/heat', { token: ctx.leadToken });
    assert.equal(res.status, 200);
    assert.equal(typeof res.json.frame_hex, 'string');
    assert.equal(res.json.cached, true);
  });

  await t.test('anti-abuse: LOW-6 3 reports / 10 min per device, then 429', async () => {
    let seedCounter = 0xa0;
    const nextSeed = () => (seedCounter++).toString(16).padStart(2, '0').repeat(32);
    // LOW-6 §4.6: 3 REPORTs / 600 s per DEVICE, so one install posts all of them.
    const floodSeed = nextSeed();
    const token = await bearerFor(ctx, floodSeed);
    const limit = REPORT_CONSTANTS.rateLimitReports;
    assert.equal(limit, 3);
    for (let i = 0; i < limit; i += 1) {
      const res = await ctx.call('POST', '/device/v1/frames', {
        token,
        body: { frame: reportFrame(floodSeed, { category: 6, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
      });
      assert.equal(res.status, 200, `report ${i + 1}/${limit} accepted`);
    }
    const over = await ctx.call('POST', '/device/v1/frames', {
      token,
      body: { frame: reportFrame(floodSeed, { category: 6, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(over.status, 429);
    assert.equal(over.json.error, 'rate_limited');

    // the window rolls: after 10 min the same device may report again
    ctx.advance(REPORT_CONSTANTS.rateLimitWindowSec + 1);
    const after = await ctx.call('POST', '/device/v1/frames', {
      token,
      body: { frame: reportFrame(floodSeed, { category: 6, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(after.status, 200);
  });

  await t.test('CORS preflight, 405 + Allow, 413 body cap, 404', async () => {
    const pre = await ctx.call('OPTIONS', '/org/v1/reports');
    assert.equal(pre.status, 204);
    // DELETE is advertised because the frozen surface (§6 #1) has DELETE /org/v1/session: without it a
    // cross-origin desk cannot sign out at all (ANNOUNCE-COMPOSE-EXPIRY, qa/announce-compose).
    assert.equal(pre.headers.get('access-control-allow-methods'), 'GET,POST,PATCH,DELETE,OPTIONS');

    const wrong = await ctx.call('POST', '/org/v1/reports');
    assert.equal(wrong.status, 405);
    assert.equal(wrong.headers.get('allow'), 'GET, OPTIONS');

    const big = await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: 'x'.repeat(5000) } });
    assert.equal(big.status, 413);
    assert.equal(big.json.error, 'body_too_large');

    assert.equal((await ctx.call('GET', '/nope')).status, 404);
    assert.equal((await ctx.call('GET', '/org/v1/health')).status, 200);

    // D4 [RULED]: the v0 desk aliases are not in the frozen list and are gone — 404 not_found, the
    // same answer as any unknown path, and NOT a 405 (the path itself no longer exists). The
    // canonical spellings must still answer; that is what makes the removal safe.
    for (const [method, path] of [
      ['POST', '/org/v1/login'],
      ['POST', '/org/v1/logout'],
      ['DELETE', '/org/v1/logout'],
      ['GET', '/org/v1/whoami'],
      ['GET', '/org/v1/heatmap'],
    ]) {
      const gone = await ctx.call(method, path, method === 'GET'
        ? { token: ctx.leadToken }
        : { token: ctx.leadToken, body: { username: 'x', password: 'y' } });
      assert.equal(gone.status, 404, `${method} ${path} is not in the frozen list`);
      assert.equal(gone.json.error, 'not_found');
    }
    assert.equal((await ctx.call('POST', '/org/v1/session', { body: { user: 'nobody', pass: 'nope' } })).status, 401, 'the canonical session route still answers');
    assert.equal((await ctx.call('GET', '/org/v1/heat', { token: ctx.leadToken })).status, 200, 'the canonical heat route still answers');
  });
});

test('ORG-BACKEND: state survives a restart (SQLite WAL on disk)', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'linkup-org-'));
  const dbPath = path.join(dir, 'org.db');
  const leadToken = 'restart-bootstrap-lead-token-9876543210';

  let clock = T0;
  const mk = () => createOrgServer({
    port: 0, dbPath, signingSeedHex: DEMO_SEED, deskToken: leadToken,
    now: () => clock, log: () => {},
    heatProxy: { get: async () => ({ ok: true, body: { frame_hex: 'cd'.repeat(63) } }), status: () => ({}) },
  });

  const first = mk();
  const { port } = await first.start();
  const base = `http://127.0.0.1:${port}`;
  // one install key signs the enrollment and the frame, and its pubkey IS the bearer (spec v2 §5.0)
  const seed = '77'.repeat(32);
  const dev = makeDevice(seed);
  const enrolled = await fetch(`${base}/device/v1/enroll`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ install_pubkey: dev.pk, sig: dev.signEnroll() }),
  });
  const enrollBody = await enrolled.json();
  assert.equal(enrollBody.enrolled, true, JSON.stringify(enrollBody));
  const token = dev.pk;
  const msgId = crypto.randomBytes(8).toString('hex');
  const frame = reportFrame(seed, { category: 4, lat: 43.96, lon: 28.63, createdAt: clock, msgIdHex: msgId });
  const created = await fetch(`${base}/device/v1/frames`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${token}` },
    body: JSON.stringify({ frame }),
  });
  const report = await created.json();
  assert.equal(created.status, 200, JSON.stringify(report));
  assert.equal(report.msg_id, msgId);
  first.server.close();
  first.close();
  const walExists = fs.existsSync(`${dbPath}-wal`) || fs.statSync(dbPath).size > 0;
  assert.equal(walExists, true, 'WAL/db file written to disk');

  const second = mk();
  const { port: port2 } = await second.start();
  const base2 = `http://127.0.0.1:${port2}`;
  const desk = await fetch(`${base2}/org/v1/reports`, { headers: { authorization: `Bearer ${leadToken}` } });
  const json = await desk.json();
  const found = json.reports.find((r) => r.report_id === report.msg_id);
  assert.ok(found, 'report survives the restart');
  assert.equal(found.state, 'active');
  assert.equal(found.status, 'new');
  assert.equal(found.lat, '43.960000');
  assert.equal(found.category, 4);

  // the device token and the frame feed are still usable after the restart
  const mine = await fetch(`${base2}/device/v1/reports/active`, { headers: { authorization: `Bearer ${token}` } });
  assert.equal(mine.status, 200);
  const feed = await mine.json();
  assert.ok(feed.frames.includes(frame), 'the stored frame survives the restart');
  second.server.close();
  second.close();
  fs.rmSync(dir, { recursive: true, force: true });
});

test('ORG-BACKEND: category table is the LOW-6 one (no duplicated thresholds)', () => {
  assert.equal(CATEGORIES.length, 10);
  assert.deepEqual(CATEGORIES.map((c) => c.threshold), [10, 3, 3, 3, 3, 10, 25, 25, 25, 25]);
  assert.equal(REPORT_CONSTANTS.rateLimitReports, 3);
  assert.equal(REPORT_CONSTANTS.rateLimitWindowSec, 600);
});

test('ORG-BACKEND frames: an announcement whose dst_id is not BROADCAST_ID is dropped by name (SPEC §5.1)', () => {
  // SPEC §5.1 header byte 28..36: `dst_id` MUST be BROADCAST_ID if and only if `type` is BCAST, else
  // drop (all-00 included). The rule used to hold only because dst_id sits inside the signed header,
  // so a frame signed by a trusted org key with a unicast dst_id verified ok. This pins the explicit
  // check, which is the one the Kotlin/Swift ports must copy.
  const orgKeys = { 1: DEMO_PK };
  const built = buildAlertFrame({
    signingSeedHex: DEMO_SEED,
    keyId: 1,
    text: 'Gate 3 is closed, use Gate 4',
    createdAt: 0x6b1d91e0,
    ttlSec: 1800,
    msgIdHex: 'a1b2c3d4e5f60718',
  });
  const frame = Buffer.from(built.frameHex, 'hex');
  assert.equal(frame.subarray(28, 36).toString('hex'), REPORT_CONSTANTS.broadcastId, 'the builder writes BROADCAST_ID');

  // A valid BROADCAST announcement must still verify — the check must not eat the good frame.
  const good = verifyAnnouncementFrame(built.frameHex, orgKeys);
  assert.ok(good.ok, `a valid BROADCAST frame must verify (rejected at "${good.reason}")`);
  assert.equal(good.kind, 'alert');
  assert.equal(verifyStageUpdateFrame(built.frameHex, orgKeys).ok, true, 'the back-compat alias agrees');

  // (a) a flipped dst_id, signature untouched: caught, and by the dst_id rule (not by `signature`).
  const flipped = Buffer.from(frame);
  flipped[28] ^= 0xff;
  assert.equal(verifyAnnouncementFrame(flipped.toString('hex'), orgKeys).reason, 'dst_id');

  // (b) the real hole: dst_id = a unicast-looking user_id on a BCAST frame, header RE-SIGNED by the
  //     trusted org key. Before the fix this verified ok:true, and SPEC §5.1 says drop.
  /** Copy `frame`, overwrite dst_id, re-sign so the ONLY defect left is the dst_id rule. */
  const withDst = (dstHex) => {
    const buf = Buffer.from(frame);
    Buffer.from(dstHex, 'hex').copy(buf, 28);
    const sig = crypto.sign(null, signedBytes(buf.subarray(0, 38), buf.subarray(38, buf.length - 64)),
      keyFromSeed(DEMO_SEED).privateKey);
    sig.copy(buf, buf.length - 64);
    return buf.toString('hex');
  };
  const unicast = withDst('0123456789abcdef');
  assert.equal(verifyAnnouncementFrame(unicast, orgKeys).reason, 'dst_id',
    'a correctly signed frame with a non-broadcast dst_id must be dropped by the dst_id rule');

  // (c) all-00 dst_id is the same rule (SPEC §5.1 "All-00 → drop"), never a padding accident.
  assert.equal(verifyAnnouncementFrame(withDst('0000000000000000'), orgKeys).reason, 'dst_id');

  // (d) the reason reaches the desk untranslated.
  assert.equal(frameRejectionCode('dst_id'), 'dst_id');
});

// ---------------------------------------------------------------------------------------------
// Conformance regressions (task 4bbac11d verdict): every numbered defect from the independent
// harness gets a case here so it can never come back.
// ---------------------------------------------------------------------------------------------
test('ORG-CONFORMANCE regressions: first vote wins, resolve reaches phones, alerts, contract routes', async (t) => {
  const ctx = await boot(t);
  let seedCounter = 0xc0;
  const nextSeed = () => (seedCounter++).toString(16).padStart(2, '0').repeat(32);
  const newMsgId = () => crypto.randomBytes(8).toString('hex');

  await t.test('defect 1: first vote wins — a No→Yes flip from the same device is NOT counted', async () => {
    const reportSeed = nextSeed();
    const reportId = newMsgId();
    await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, reportSeed),
      body: { frame: reportFrame(reportSeed, { category: 1, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: reportId }) },
    });
    const voterSeed = nextSeed();
    const voterToken = await bearerFor(ctx, voterSeed);
    const post = (yes) => ctx.call('POST', '/device/v1/frames', {
      token: voterToken,
      body: { frame: voteFrame(voterSeed, { reportIdHex: reportId, yes, createdAt: ctx.nowSec(), msgIdHex: newMsgId() }) },
    });

    assert.equal((await post(false)).json.yes, 0, 'first vote is No');
    const flip = await post(true);
    assert.equal(flip.status, 200, 'a re-vote is not an HTTP error (idempotent by voter)');
    assert.equal(flip.json.yes, 0, 'LOW-6 §4.2 first vote wins: the tally never flips');
    assert.equal(flip.json.counted, false);

    const feed = await ctx.call('GET', '/device/v1/reports/active', { token: voterToken });
    const row = feed.json.reports.find((r) => r.report_id === reportId);
    assert.equal(row.yes, 0);
    assert.equal(row.no, 1);
  });

  await t.test('defect 2: the desk resolve publishes a RESOLVE frame into the device frames[]', async () => {
    const reportId = newMsgId();
    const resolveSeed = nextSeed();
    await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, resolveSeed),
      body: { frame: reportFrame(resolveSeed, { category: 5, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: reportId }) },
    });
    // frozen spelling: PATCH {status:"resolved"} and a {status} response
    const res = await ctx.call('PATCH', `/org/v1/reports/${reportId}`, { token: ctx.leadToken, body: { status: 'resolved' } });
    assert.equal(res.status, 200);
    assert.equal(res.json.status, 'resolved');
    assert.equal(res.json.resolution_kind, REPORT_CONSTANTS.kindResolve);

    const feed = await ctx.call('GET', '/device/v1/reports/active', { token: await enrollDevice(ctx, makeDevice()) });
    const frames = feed.json.frames.map((hex) => verifyFrame(hex, { 1: DEMO_PK }));
    const resolves = frames.filter((d) => d.ok && d.kind === 'resolve' && d.reportId === reportId);
    assert.equal(resolves.length, 1, 'exactly one RESOLVE frame for the report must be served to phones');
    assert.equal(resolves[0].ttlSec, REPORT_CONSTANTS.resolveTtlSec);
    assert.equal(feed.json.reports.find((r) => r.report_id === reportId).status, 'resolved');

    // idempotent: a second resolve emits no second frame
    const again = await ctx.call('PATCH', `/org/v1/reports/${reportId}`, { token: ctx.leadToken, body: { status: 'resolved' } });
    assert.equal(again.status, 200);
    assert.equal(again.json.emitted, false);
    const feed2 = await ctx.call('GET', '/device/v1/reports/active', { token: await enrollDevice(ctx, makeDevice()) });
    const count2 = feed2.json.frames.filter((hex) => {
      const d = verifyFrame(hex, { 1: DEMO_PK });
      return d.ok && d.kind === 'resolve' && d.reportId === reportId;
    }).length;
    assert.equal(count2, 1, 'no duplicate RESOLVE frame');

    // dismiss is a desk-only closure: 200, status dismissed, and visible in ?status=dismissed
    const id2 = newMsgId();
    const oneSeed = nextSeed();
    await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, oneSeed),
      body: { frame: reportFrame(oneSeed, { category: 8, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: id2 }) },
    });
    const dis = await ctx.call('PATCH', `/org/v1/reports/${id2}`, { token: ctx.leadToken, body: { status: 'dismissed' } });
    assert.equal(dis.status, 200);
    assert.equal(dis.json.status, 'dismissed');
    const filtered = await ctx.call('GET', '/org/v1/reports?status=dismissed', { token: ctx.leadToken });
    assert.equal(filtered.status, 200);
    assert.ok(filtered.json.reports.some((r) => r.report_id === id2), '?status= filters the workflow');
    assert.equal(filtered.json.reports.every((r) => r.status === 'dismissed'), true);
    // every row carries both fields, and ?state= addresses the lifecycle
    const all = await ctx.call('GET', '/org/v1/reports', { token: ctx.leadToken });
    for (const row of all.json.reports) {
      assert.ok(['new', 'ack', 'resolved', 'dismissed'].includes(row.status), `workflow status on ${row.report_id}: ${row.status}`);
      // The LOW-6 lifecycle is core/reports/report.mjs's vocabulary (active|escalated|expired|resolved)
      // plus the organizer's own 'dismissed' closure, which is frozen wire on the device route.
      assert.ok(
        ['active', 'escalated', 'expired', 'resolved', 'dismissed'].includes(row.state),
        `lifecycle state on ${row.report_id}: ${row.state}`,
      );
    }
    const byState = await ctx.call('GET', '/org/v1/reports?state=resolved', { token: ctx.leadToken });
    assert.equal(byState.status, 200);
    assert.ok(byState.json.reports.every((r) => r.state === 'resolved'));
    assert.ok(byState.json.reports.some((r) => r.report_id === reportId));
    assert.equal(typeof all.json.counts.workflow.new, 'number', 'counts carry the workflow breakdown');
    assert.equal(typeof all.json.counts.escalated, 'number', 'counts keep the lifecycle names');

    assert.equal((await ctx.call('PATCH', `/org/v1/reports/${newMsgId()}`, { token: ctx.leadToken, body: { status: 'resolved' } })).json.error, 'not_found');
    assert.equal((await ctx.call('PATCH', `/org/v1/reports/${id2}`, { token: ctx.leadToken, body: { status: 'banana' } })).status, 400);
    // legacy {action} spelling still works
    const legacyId = newMsgId();
    const legacySeed = nextSeed();
    await ctx.call('POST', '/device/v1/frames', {
      token: await bearerFor(ctx, legacySeed),
      body: { frame: reportFrame(legacySeed, { category: 6, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: legacyId }) },
    });
    assert.equal((await ctx.call('PATCH', `/org/v1/reports/${legacyId}`, { token: ctx.leadToken, body: { action: 'resolve' } })).status, 200);
  });

  await t.test('defect 3: ALERT announcements are publishable, sign kind 0x01, and reach devices', async () => {
    const res = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { kind: 'alert', text: 'Gate 3 is closed, use Gate 4', audience: { kind: 'zones', zone_ids: [3] }, expires_ts: ctx.nowSec() + 600 },
    });
    assert.equal(res.status, 201, JSON.stringify(res.json));
    assert.equal(res.json.kind, 'alert');
    assert.deepEqual(res.json.audience, { kind: 'zones', zone_ids: [3] });
    const decoded = verifyStageUpdateFrame(res.json.frame_hex, { 1: DEMO_PK });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.kind, 'alert', 'a text announcement must be BCAST kind 0x01');
    assert.equal(decoded.keyId, 1);
    assert.equal(decoded.text, 'Gate 3 is closed, use Gate 4');

    // v0 desk body {title, body, priority, audience, expires_ts} is accepted too
    const v0 = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { title: 'Water point', body: 'moved to zone 7', priority: 1, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 60 },
    });
    assert.equal(v0.status, 201);
    assert.equal(verifyStageUpdateFrame(v0.json.frame_hex, { 1: DEMO_PK }).kind, 'alert');
    assert.equal((await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { title: 'T'.repeat(81), body: 'x', priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() } })).status, 400);
    assert.equal((await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { title: 'ok', body: 'ok', priority: 3, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() } })).status, 400);
    assert.equal((await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { kind: 'alert', text: 'x'.repeat(201) } })).status, 400);

    // device feed: same signed bytes, ?since honoured
    const deviceToken = await enrollDevice(ctx, makeDevice());
    const feed = await ctx.call('GET', '/device/v1/announcements', { token: deviceToken });
    assert.equal(feed.status, 200);
    const ours = feed.json.announcements.find((a) => a.id === res.json.id);
    assert.equal(ours.frame_hex, res.json.frame_hex, 'the device must receive the identical signed bytes');
    const future = await ctx.call('GET', `/device/v1/announcements?since=${ctx.nowSec() + 3600}`, { token: deviceToken });
    assert.equal(future.json.announcements.length, 0, '?since=<future> must return nothing');

    // desk history with ?since=
    const history = await ctx.call('GET', '/org/v1/announcements?since=0', { token: ctx.leadToken });
    assert.equal(history.status, 200);
    assert.ok(history.json.announcements.some((a) => a.id === res.json.id));
  });

  /**
   * [ANNOUNCE-COMPOSE-EXPIRY] REGRESSION (found by qa/announce-compose): the desk composer sends an
   * ABSOLUTE `expires_ts`, and the signed frame carries a TTL. The server used to sign the 1800 s
   * default whenever `ttl_sec` was absent — which the desk never sends — so the frame said 30 minutes
   * no matter what the organizer chose, while `GET /device/v1/announcements` reported the chosen
   * value. The phone receives BOTH statements in one row and the iOS receive gate
   * (`AnnouncementDTO.verifiedAnnouncement`) discards the row when either disagrees with the frame, so
   * the desk said "sent"/"Signed" and the phone showed nothing. Recomposing with the default 60
   * minutes was enough to hit it; only an expiry of exactly 30 minutes worked by accident.
   *
   * These assertions pin the invariant on all three announcement shapes: one expiry, agreed on by the
   * signed frame, the stored row, the desk history and the device feed.
   */
  await t.test('regression: the signed TTL follows the desk expiry, and the device row agrees with the frame', async () => {
    /** header byte 14..18 = created_at (u32 BE), byte 18..20 = ttl_sec (u16 BE), docs/SPEC.md §5.2 */
    const frameClock = (frameHex) => {
      const bytes = Buffer.from(frameHex, 'hex');
      const createdAt = bytes.readUInt32BE(14);
      const ttlSec = bytes.readUInt16BE(18);
      return { createdAt, ttlSec, expiresAt: createdAt + ttlSec };
    };
    const deviceToken = await enrollDevice(ctx, makeDevice());
    const publish = async (body) => {
      const res = await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body });
      assert.equal(res.status, 201, `POST /org/v1/announcements -> ${res.status} ${JSON.stringify(res.json)}`);
      return res.json;
    };
    /** the invariant the phone's receive gate checks: row and frame state ONE expiry */
    const assertAgrees = async (published, label) => {
      const clock = frameClock(published.frame_hex);
      const feed = await ctx.call('GET', '/device/v1/announcements', { token: deviceToken });
      assert.equal(feed.status, 200);
      const row = feed.json.announcements.find((a) => a.id === published.id);
      assert.ok(row, `${label}: the published announcement must reach the device feed`);
      assert.equal(row.ttl_sec, clock.ttlSec, `${label}: device ttl_sec ${row.ttl_sec} must equal the frame's ${clock.ttlSec}`);
      assert.equal(row.expires_ts, clock.expiresAt, `${label}: device expires_ts ${row.expires_ts} must equal the frame's expiresAt ${clock.expiresAt}`);
      assert.equal(row.created_at, clock.createdAt, `${label}: device created_at must equal the frame's`);
      assert.equal(published.ttl_sec, clock.ttlSec, `${label}: the POST answer must report the TTL it signed`);
      assert.equal(published.expires_ts, clock.expiresAt, `${label}: the POST answer must report the instant it signed`);
      // the frame is still a verified BCAST 0x03 either way — the fix changes a value, never the wire
      const decoded = verifyStageUpdateFrame(published.frame_hex, { 1: DEMO_PK });
      assert.equal(decoded.ok, true, `${label}: ${decoded.reason}`);
      assert.equal(decoded.ttlSec, clock.ttlSec);
      return { clock, row };
    };

    // 1. the composer's own shapes: the v0 {title, body} desk body with a one-minute expiry
    const shortLived = await publish({ title: 'Gate 3 closing', body: 'use Gate 4 for 1 minute', priority: 2, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 60 });
    const shortClock = (await assertAgrees(shortLived, 'v0 body, 60 s')).clock;
    assert.ok(shortClock.ttlSec <= 60 && shortClock.ttlSec >= 59, `v0 body: signed TTL must follow expires_ts (60 s), got ${shortClock.ttlSec}`);

    // 2. the composer's DEFAULT: 60 minutes (the case that silently vanished on iOS)
    const defaultLived = await publish({ title: 'Water point', body: 'moved to zone 7', priority: 1, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 3600 });
    const defaultClock = (await assertAgrees(defaultLived, 'v0 body, 60 min')).clock;
    assert.ok(defaultClock.ttlSec <= 3600 && defaultClock.ttlSec >= 3599, `v0 body: the 60-minute default must sign 3600 s, got ${defaultClock.ttlSec}`);

    // 3. the spec §6 #6 alert body carries the same absolute expiry
    const alertLived = await publish({ kind: 'alert', text: 'Gate 3 is closed, use Gate 4', audience: { kind: 'all' }, expires_ts: ctx.nowSec() + 600 });
    const alertClock = (await assertAgrees(alertLived, 'alert body, 600 s')).clock;
    assert.ok(alertClock.ttlSec <= 600 && alertClock.ttlSec >= 599, `alert body: signed TTL must follow expires_ts (600 s), got ${alertClock.ttlSec}`);

    // 4. the stage-update body (it used to ignore expires_ts entirely)
    const stageLived = await publish({ type: 'stage_update', stage: 'Main', act: 'Signal Coast', audience: { kind: 'all' }, expires_ts: ctx.nowSec() + 900 });
    const stageClock = (await assertAgrees(stageLived, 'stage_update body, 900 s')).clock;
    assert.ok(stageClock.ttlSec <= 900 && stageClock.ttlSec >= 899, `stage_update body: signed TTL must follow expires_ts (900 s), got ${stageClock.ttlSec}`);

    // 5. beyond the ruled 6 h ceiling the value is clamped, never allowed to disagree with the frame
    const tooLong = await publish({ title: 'All-day', body: 'capped at the ruled ceiling', priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 24 * 3600 });
    assert.equal((await assertAgrees(tooLong, 'v0 body, 24 h')).clock.ttlSec, ORG_CONSTANTS.announcementTtlMaxSec,
      'an expiry beyond the ruled ceiling must be clamped to announcementTtlMaxSec, not signed as a disagreement');

    // 6. an expiry already in the past still produces an agreeing (born-expired) announcement
    const past = await publish({ title: 'Stale', body: 'expires_ts is behind the server clock', priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() - 600 });
    assert.equal((await assertAgrees(past, 'v0 body, past expires_ts')).clock.ttlSec, 1,
      'a past expires_ts must clamp to the 1 s minimum so the frame and the row still agree');

    // 7. an explicit `ttl_sec` keeps winning over the absolute instant (frozen pre-existing rule)
    const explicitTtl = await publish({ kind: 'alert', text: 'explicit ttl wins', ttl_sec: 120, expires_ts: ctx.nowSec() + 3600 });
    assert.equal((await assertAgrees(explicitTtl, 'alert body, ttl_sec 120 + expires_ts')).clock.ttlSec, 120,
      'an explicit ttl_sec must win over expires_ts, and the echoed expires_ts must then follow it');

    // 8. the desk history and the device feed state the same thing
    const history = await ctx.call('GET', '/org/v1/announcements?since=0', { token: ctx.leadToken });
    assert.equal(history.status, 200);
    const historyRow = history.json.announcements.find((a) => a.id === defaultLived.id);
    assert.equal(historyRow.expires_ts, defaultLived.expires_ts, 'the desk history must report the signed expiry');
  });

  /**
   * [ANNOUNCE-COMPOSE-EXPIRY] REGRESSION (found by qa/announce-compose, in the sign-in/sign-out ends of
   * the compose flow): the CORS preflight advertised `GET,POST,PATCH,OPTIONS`, so a desk served from a
   * different origin — the documented `organizer-web/…?api=http://host:8788` dev/staging mode — could
   * not send `DELETE /org/v1/session`: chromium refused the preflight, the desk printed "Signed out. The
   * session token was revoked on the server", and the token stayed valid for its full 12 h. Stating a
   * revocation that did not happen is the bug; the missing method is the one-line cause.
   */
  await t.test('regression: the preflight advertises DELETE and the session really is revoked', async () => {
    const preflight = await ctx.call('OPTIONS', '/org/v1/session');
    assert.equal(preflight.status, 204);
    const allowed = String(preflight.headers.get('access-control-allow-methods') ?? '');
    assert.match(allowed, /(^|,)\s*DELETE\s*(,|$)/, `cross-origin sign-out needs DELETE in Access-Control-Allow-Methods, got "${allowed}"`);
    assert.equal(preflight.headers.get('access-control-allow-origin'), '*');

    await ctx.call('POST', '/org/v1/users', { token: ctx.leadToken, body: { username: 'desk-signout', password: 'organizer-password-9', role: 'organizer' } });
    const session = await ctx.call('POST', '/org/v1/session', { body: { user: 'desk-signout', pass: 'organizer-password-9' } });
    assert.equal(session.status, 200, JSON.stringify(session.json));
    assert.equal((await ctx.call('GET', '/org/v1/reports', { token: session.json.token })).status, 200);

    const revoke = await ctx.call('DELETE', '/org/v1/session', { token: session.json.token });
    assert.equal(revoke.status, 204, `DELETE /org/v1/session must answer 204, got ${revoke.status}`);
    assert.equal((await ctx.call('GET', '/org/v1/reports', { token: session.json.token })).status, 401,
      'a revoked token must stop working — otherwise the desk claimed a revocation it never performed');
    assert.equal((await ctx.call('POST', '/org/v1/announcements', { token: session.json.token, body: { title: 'x', body: 'y' } })).status, 401);
  });

  await t.test('surface: POST/DELETE /org/v1/session, /whoami, /heat, /venues, PATCH /pois/{id}', async () => {
    // session with the frozen {user,pass} spelling
    const session = await ctx.call('POST', '/org/v1/session', { body: { user: 'bootstrap-lead', pass: 'unused' } });
    assert.equal(session.status, 401, 'the bootstrap token is not a password');
    assert.equal(session.json.error, 'unauthorized');

    await ctx.call('POST', '/org/v1/users', { token: ctx.leadToken, body: { username: 'desk2', password: 'organizer-password-2', role: 'organizer' } });
    const ok = await ctx.call('POST', '/org/v1/session', { body: { user: 'desk2', pass: 'organizer-password-2' } });
    assert.equal(ok.status, 200);
    assert.equal(typeof ok.json.expires_ts, 'number');
    assert.match(ok.json.token, /^[0-9a-f]{64}$/);

    // §6 #1: POST /org/v1/session is the ONLY place the session identity is returned — there is no
    // GET /whoami in the frozen list, so this probe reads the sign-in answer itself.
    assert.equal(ok.status, 200);
    assert.equal(ok.json.username, 'desk2');
    assert.equal(ok.json.role, 'organizer');
    assert.ok(ok.json.key_id >= 1 && ok.json.key_id <= 8);

    // spec v2 §6 #1 [RULED]: {"secret"} -> 201 {token, expires_at, username, role, key_id}
    const ruled = await ctx.call('POST', '/org/v1/session', { body: { secret: 'organizer-password-2' } });
    assert.equal(ruled.status, 201, JSON.stringify(ruled.json));
    assert.equal(ruled.json.username, 'desk2');
    assert.equal(ruled.json.role, 'organizer');
    assert.equal(typeof ruled.json.expires_at, 'number');
    assert.ok(ruled.json.key_id >= 1 && ruled.json.key_id <= 8, 'the session carries the signer key_id');
    assert.equal((await ctx.call('GET', '/org/v1/reports', { token: ruled.json.token })).status, 200);
    assert.equal((await ctx.call('POST', '/org/v1/session', { body: { secret: 'wrong-secret' } })).status, 401);
    assert.equal((await ctx.call('POST', '/org/v1/session', { body: { secret: 'wrong-secret' } })).json.error, 'unauthorized');

    const del = await ctx.call('DELETE', '/org/v1/session', { token: ok.json.token });
    assert.equal(del.status, 204);
    assert.equal((await ctx.call('GET', '/org/v1/reports', { token: ok.json.token })).status, 401, 'the token is revoked');

    // heat read carries zones[] derived from the signed frame
    const heat = await ctx.call('GET', '/org/v1/heat', { token: ctx.leadToken });
    assert.equal(heat.status, 200);
    assert.ok(Array.isArray(heat.json.zones) && heat.json.zones.length > 0);

    // venues + POIs
    const venues = await ctx.call('GET', '/org/v1/venues', { token: ctx.leadToken });
    assert.equal(venues.status, 200);
    assert.ok(Array.isArray(venues.json.pois) && venues.json.pois.length > 0);
    const poi = venues.json.pois[0];
    assert.equal(typeof poi.id, 'string');
    const patched = await ctx.call('PATCH', `/org/v1/pois/${poi.id}`, { token: ctx.leadToken, body: { status: 'busy' } });
    assert.equal(patched.status, 200);
    assert.equal(patched.json.status, 'busy');
    const after = await ctx.call('GET', '/org/v1/venues', { token: ctx.leadToken });
    assert.equal(after.json.pois.find((x) => x.id === poi.id).status, 'busy');
    assert.equal((await ctx.call('PATCH', `/org/v1/pois/${poi.id}`, { token: ctx.leadToken, body: { status: 'banana' } })).status, 400);
    assert.equal((await ctx.call('PATCH', '/org/v1/pois/does-not-exist', { token: ctx.leadToken, body: { status: 'open' } })).status, 404);

    // heat write without a configured uplink token is a clean 503, not a hang
    assert.equal((await ctx.call('POST', '/org/v1/heat/3', { token: ctx.leadToken, body: { level: 4 } })).status, 503);
    assert.equal((await ctx.call('POST', '/org/v1/heat/999', { token: ctx.leadToken, body: { level: 4 } })).status, 400);
    assert.equal((await ctx.call('POST', '/org/v1/heat/3', { token: ctx.leadToken, body: { level: 9 } })).status, 400);
  });

  await t.test('audience: the device feed is zone-scoped, broadcasts still reach everyone', async () => {
    const token = await enrollDevice(ctx, makeDevice());
    const broad = await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { kind: 'alert', text: 'Everyone: gates open' } });
    const zoned = await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { kind: 'alert', text: 'Zone 3 water point', audience: { kind: 'zones', zone_ids: [3] } } });
    assert.equal(broad.status, 201);
    assert.equal(zoned.status, 201);
    for (const q of ['?zone=9', '?zone_id=9', '?zones=9']) {
      const feed = await ctx.call('GET', `/device/v1/announcements${q}`, { token });
      assert.equal(feed.status, 200);
      const leaked = feed.json.announcements.filter((a) => {
        const zs = Array.isArray(a.audience?.zone_ids) ? a.audience.zone_ids.map(Number) : [];
        return zs.length > 0 && !zs.includes(9);
      });
      assert.equal(leaked.length, 0, `${q} leaked ${leaked.map((a) => a.id).join(',')}`);
      assert.ok(feed.json.announcements.some((a) => a.id === broad.json.id), `${q} must still deliver the broadcast`);
    }
    const inZone = await ctx.call('GET', '/device/v1/announcements?zone=3', { token });
    assert.ok(inZone.json.announcements.some((a) => a.id === zoned.json.id), 'a zone 3 reader must get the zone 3 alert');
    assert.equal((await ctx.call('GET', '/device/v1/announcements?zone=abc', { token })).status, 400);
  });

  await t.test('ruling: a duplicate REPORT frame is an idempotent accept, never a 409', async () => {
    const dupSeed = nextSeed();
    const frame = reportFrame(dupSeed, { category: 4, lat: 43.96, lon: 28.63, createdAt: ctx.nowSec(), msgIdHex: newMsgId() });
    const token = await bearerFor(ctx, dupSeed);
    const first = await ctx.call('POST', '/device/v1/frames', { token, body: { frame } });
    assert.equal(first.status, 200);
    const second = await ctx.call('POST', '/device/v1/frames', { token, body: { frame } });
    assert.equal(second.status, 200, 'phones retry queued frames: never 409');
    assert.equal(second.json.duplicate, true);
  });
});

// ---------------------------------------------------------------------------------------------
// /device/v1 surface (spec v2 §5, task 31c6f284): the four gaps the device harness found.
// ---------------------------------------------------------------------------------------------
test('DEVICE SURFACE: install-owned frames, alert priority, server_time cursor', async (t) => {
  const ctx = await boot(t);
  const seed = (n) => n.toString(16).padStart(2, '0').repeat(32);
  const msgId = () => crypto.randomBytes(8).toString('hex');

  await t.test('a frame is bound to the install that owns it; frames[] stays a shared feed', async () => {
    const aSeed = seed(0xd1);
    const bSeed = seed(0xd2);
    const aToken = await bearerFor(ctx, aSeed);
    const bToken = await bearerFor(ctx, bSeed);

    // B's own frame, posted by A, is refused on identity (never on visibility)
    const forB = reportFrame(bSeed, { category: 3, lat: 43.9633, lon: 28.6433, createdAt: ctx.nowSec(), msgIdHex: msgId() });
    const refused = await ctx.call('POST', '/device/v1/frames', { token: aToken, body: { frame: forB } });
    assert.equal(refused.status, 403);
    assert.equal(refused.json.error, 'frame_not_owned');

    // B posts exactly the same frame and it is accepted
    const bOwn = reportFrame(bSeed, { category: 3, lat: 43.9644, lon: 28.6444, createdAt: ctx.nowSec(), msgIdHex: msgId() });
    assert.equal((await ctx.call('POST', '/device/v1/frames', { token: bToken, body: { frame: bOwn } })).json.accepted, true);

    // §5.2: A's feed still carries B's frame — convergence is shared, isolation is on identity
    const aFeed = await ctx.call('GET', '/device/v1/reports/active', { token: aToken });
    assert.ok(aFeed.json.frames.includes(bOwn), 'frames[] is the shared convergence feed');
  });

  await t.test('alert priority 0..2 is accepted, stored and carried end to end', async () => {
    const device = await bearerFor(ctx, seed(0xd3));
    for (const priority of [0, 1, 2]) {
      const pub = await ctx.call('POST', '/org/v1/announcements', {
        token: ctx.leadToken,
        body: { kind: 'alert', text: `priority ${priority}`, audience: { kind: 'all', zone_ids: [] }, priority },
      });
      assert.equal(pub.status, 201, JSON.stringify(pub.json));
      assert.equal(pub.json.priority, priority);
      const feed = await ctx.call('GET', '/device/v1/announcements?since=0', { token: device });
      const entry = feed.json.announcements.find((a) => a.msg_id === pub.json.msg_id);
      assert.equal(Number(entry.priority), priority);
    }
    // out of range is a 400, and the key set is closed only for the SUPERSEDED v0 names
    const bad = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken, body: { kind: 'alert', text: 'x', audience: { kind: 'all', zone_ids: [] }, priority: 3 },
    });
    assert.equal(bad.status, 400);
    assert.equal(bad.json.error, 'invalid_priority');
    const extra = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { kind: 'alert', text: 'tolerated', audience: { kind: 'all', zone_ids: [] }, priority: 1, desk_note: 'x', trace_id: 'abc' },
    });
    assert.equal(extra.status, 201, 'a desk annotation is not a contract field: it is ignored, not a 400');
    const superseded = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken, body: { kind: 'alert', text: 'x', title: 'old shape' },
    });
    assert.equal(superseded.status, 400);
    assert.equal(superseded.json.error, 'unknown_field:title', 'the superseded v0 names are still rejected by name');
  });

  await t.test('ANNOUNCE-DESK-TEXT: a composed announcement carries its real text, title and a verified frame', async () => {
    const device = await bearerFor(ctx, seed(0xd6));
    const alert = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { kind: 'alert', text: 'Water point moved\nZone 7, behind the bar', audience: { kind: 'all', zone_ids: [] } },
    });
    assert.equal(alert.status, 201, JSON.stringify(alert.json));
    assert.equal(alert.json.title, 'Water point moved');
    assert.equal(alert.json.body, 'Zone 7, behind the bar');
    assert.equal(alert.json.text, 'Water point moved\nZone 7, behind the bar');
    assert.deepEqual(alert.json.verify, { ok: true, key_id: 1 });

    const desk = await ctx.call('GET', '/org/v1/announcements?since=0', { token: ctx.leadToken });
    assert.equal(desk.status, 200);
    const deskRow = desk.json.announcements.find((a) => a.id === alert.json.id);
    assert.equal(deskRow.title, 'Water point moved', 'the history row must not render "alert announcement"');
    assert.equal(deskRow.body, 'Zone 7, behind the bar');
    assert.equal(deskRow.frame_hex, alert.json.frame_hex, 'the signed frame bytes are unchanged');
    const signed = verifyStageUpdateFrame(deskRow.frame_hex, { 1: DEMO_PK });
    assert.equal(signed.ok, true, signed.reason);
    assert.equal(deskRow.text, signed.text, 'the DTO text is the signed text, not a second copy');
    assert.deepEqual(deskRow.verify, { ok: true, key_id: 1 });

    // the device feed carries the same text and the same verdict, from the same bytes
    const feed = await ctx.call('GET', '/device/v1/announcements?since=0', { token: device });
    const deviceRow = feed.json.announcements.find((a) => a.msg_id === alert.json.id);
    assert.equal(deviceRow.frame_hex, alert.json.frame_hex);
    assert.equal(deviceRow.text, 'Water point moved\nZone 7, behind the bar');
    assert.deepEqual(deviceRow.verify, { ok: true, key_id: 1 });

    // a single-line alert has no body, and a stage update derives its title from what it signed
    const oneLine = await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { kind: 'alert', text: 'Gates open' } });
    assert.equal(oneLine.json.title, 'Gates open');
    assert.equal(oneLine.json.body, null);
    const stage = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { type: 'stage_update', stage: 'Main', act: 'Signal Coast', crowd: 2, audience: { kind: 'all', zone_ids: [] } },
    });
    assert.equal(stage.status, 201, JSON.stringify(stage.json));
    assert.equal(stage.json.title, 'Main - Signal Coast');
    const stageRow = (await ctx.call('GET', '/org/v1/announcements?since=0', { token: ctx.leadToken }))
      .json.announcements.find((a) => a.id === stage.json.id);
    assert.equal(stageRow.title, 'Main - Signal Coast');
    assert.equal(stageRow.stage.stage, 'Main');
    assert.deepEqual(stageRow.verify, { ok: true, key_id: 1 });

    // a v0 row keeps the desk's own title/body instead of the derived ones
    const v0 = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { title: 'Water point', body: 'moved to zone 7', priority: 1, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 60 },
    });
    const v0Row = (await ctx.call('GET', '/org/v1/announcements?since=0', { token: ctx.leadToken }))
      .json.announcements.find((a) => a.id === v0.json.id);
    assert.equal(v0Row.title, 'Water point');
    assert.equal(v0Row.body, 'moved to zone 7');

    // a stored frame that no longer verifies (rotated key, corrupt blob) degrades to its stored
    // columns and reports verify.ok=false instead of failing the whole history feed
    const tamperedHex = `${deskRow.frame_hex.slice(0, -1)}${deskRow.frame_hex.endsWith('0') ? '1' : '0'}`;
    ctx.app.db.prepare(`INSERT INTO announcements (id, kind, frame_hex, title, body, priority, audience, created_at, expires_ts, created_by)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
      .run('ffffffffffffffff', 'alert', tamperedHex, 'Legacy row', null, 0,
        JSON.stringify({ kind: 'all', zone_ids: [] }), ctx.nowSec(), ctx.nowSec() + 60, 'bootstrap-lead');
    const history = await ctx.call('GET', '/org/v1/announcements?since=0', { token: ctx.leadToken });
    assert.equal(history.status, 200, 'one unverifiable row must not break the feed');
    const legacy = history.json.announcements.find((a) => a.id === 'ffffffffffffffff');
    assert.equal(legacy.title, 'Legacy row');
    assert.equal(legacy.text, null);
    assert.equal(legacy.verify.ok, false);
    assert.equal(legacy.verify.reason, 'signature');
  });

  await t.test('GET /device/v1/announcements carries server_time (the phone cursor is not its clock)', async () => {
    const device = await bearerFor(ctx, seed(0xd4));
    await ctx.call('POST', '/org/v1/announcements', { token: ctx.leadToken, body: { kind: 'alert', text: 'cursor probe' } });
    const feed = await ctx.call('GET', '/device/v1/announcements', { token: device });
    assert.equal(feed.status, 200);
    assert.equal(typeof feed.json.server_time, 'number', 'spec v2 §5.3 pins the envelope');
    assert.equal(feed.json.server_time, ctx.nowSec());
    const item = feed.json.announcements[0];
    for (const key of ['msg_id', 'kind', 'key_id', 'created_at', 'ttl_sec', 'frame_hex']) {
      assert.ok(item[key] !== undefined, `each announcement carries ${key}, got [${Object.keys(item).join(', ')}]`);
    }
    // the cursor is inclusive of the server's own timestamp
    const same = await ctx.call('GET', `/device/v1/announcements?since=${feed.json.server_time}`, { token: device });
    assert.equal(same.status, 200);
    const future = await ctx.call('GET', `/device/v1/announcements?since=${feed.json.server_time + 60}`, { token: device });
    assert.equal(future.json.announcements.length, 0);
  });
});

test('HEAT honesty: a dead uplink is reported as NOT DEPLOYED, not as a plain outage', async (t) => {
  await t.test('the proxy classifies a refused connection instead of guessing', async () => {
    const { createHeatProxy } = await import('./heat.mjs');
    // 127.0.0.1:1 is the canonical "nobody is listening": no fixture server, no stub, a real socket.
    const proxy = createHeatProxy({ baseUrl: 'http://127.0.0.1:1', timeoutMs: 800 });
    assert.equal(proxy.status().state, 'unprobed', 'before the first read it claims nothing');
    assert.equal(proxy.status().deployed, null);
    const result = await proxy.get({ nowMs: Date.now() });
    assert.equal(result.ok, false);
    assert.equal(result.kind, 'not_deployed', `a refused connection is "not deployed", got ${result.kind} (${result.error})`);
    const status = proxy.status();
    assert.equal(status.deployed, false);
    assert.equal(status.state, 'not_deployed');
    assert.match(String(status.last_error), /^not_deployed:/);
    // the older keys stay, so a reader written against the previous shape does not break
    assert.equal(status.baseUrl, 'http://127.0.0.1:1');
    assert.equal(status.lastError, status.last_error);
  });

  await t.test('GET /org/v1/heat says so out loud, and /org/v1/health admits it without a request', async () => {
    const app = createOrgServer({
      port: 0,
      dbPath: ':memory:',
      signingSeedHex: DEMO_SEED,
      deskToken: 'heat-honesty-lead-token-0123456789',
      log: () => {},
      heatProxy: {
        get: async () => ({ ok: false, kind: 'not_deployed', error: 'not_deployed:ECONNREFUSED' }),
        status: () => ({ base_url: 'http://127.0.0.1:8787', deployed: false, state: 'not_deployed' }),
      },
    });
    const { port } = await app.start();
    t.after(() => {
      app.server.close();
      app.close();
    });
    const base = `http://127.0.0.1:${port}`;
    const token = 'heat-honesty-lead-token-0123456789';

    const health = await fetch(`${base}/org/v1/health`);
    const healthJson = await health.json();
    assert.equal(healthJson.heat.deployed, false, 'health states heat is not deployed');
    assert.equal(healthJson.heat.state, 'not_deployed');

    const unauth = await fetch(`${base}/org/v1/heat`);
    assert.equal(unauth.status, 401, 'the heat read still needs a desk bearer');

    const res = await fetch(`${base}/org/v1/heat`, { headers: { authorization: `Bearer ${token}` } });
    assert.equal(res.status, 503);
    const body = await res.json();
    assert.equal(body.error, 'heat_not_deployed', `got ${JSON.stringify(body)}`);
    assert.equal(body.deployed, false);
    assert.equal(body.base_url, 'http://127.0.0.1:8787', 'it names where it looked');
    assert.match(body.detail, /not part of this deployment/);
    assert.equal(body.zones, undefined, 'no levels are invented');
    assert.equal(body.frame_hex, undefined, 'no signed frame is invented');
  });

  await t.test('a deployed-but-silent uplink keeps the other word: heatmap_unavailable', async () => {
    const app = createOrgServer({
      port: 0,
      dbPath: ':memory:',
      signingSeedHex: DEMO_SEED,
      deskToken: 'heat-degraded-lead-token-0123456789',
      log: () => {},
      heatProxy: {
        get: async () => ({ ok: false, kind: 'timeout', error: 'timeout' }),
        status: () => ({ base_url: 'http://127.0.0.1:8787', deployed: null, state: 'timeout' }),
      },
    });
    const { port } = await app.start();
    try {
      const res = await fetch(`http://127.0.0.1:${port}/org/v1/heat`, {
        headers: { authorization: 'Bearer heat-degraded-lead-token-0123456789' },
      });
      assert.equal(res.status, 503);
      const body = await res.json();
      assert.equal(body.error, 'heatmap_unavailable');
      assert.equal(body.deployed, null, 'a timeout does not claim the service is absent');
    } finally {
      app.server.close();
      app.close();
    }
  });
});

// =============================================================================================
// ORG-KEYS (announcement key distribution): GET /org/v1/keys serves the PUBLIC key ring.
//
// Why these tests exist: both app trust stores ship EMPTY (android/app/src/main/assets/org_keys.json,
// ios/LinkUp/Resources/org_keys.json), so before this endpoint NOTHING on a shipping build could
// verify a desk announcement. The point of the endpoint is exactly one property — a frame the desk
// really signed verifies under the keys it served, and nothing secret rides along — so that is what
// is measured here, against the repo's own createOrgServer.
// =============================================================================================

test('ORG-KEYS: GET /org/v1/keys serves the PUBLIC key ring a phone needs to verify a desk frame', async (t) => {
  const ctx = await boot(t);

  /** Publish one REAL desk announcement and return its signed frame hex. */
  async function publishAlert(text) {
    const res = await ctx.call('POST', '/org/v1/announcements', {
      token: ctx.leadToken,
      body: { kind: 'alert', text, audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 600 },
    });
    assert.equal(res.status, 201, JSON.stringify(res.json));
    return res.json.frame_hex;
  }

  await t.test('unauthenticated 200, honest cache headers, 304 revalidation, 405 on a write', async () => {
    // No Authorization header anywhere in this test: public key material, no credential.
    const res = await ctx.call('GET', '/org/v1/keys');
    assert.equal(res.status, 200, JSON.stringify(res.json));
    assert.equal(
      res.headers.get('cache-control'),
      'public, max-age=300, must-revalidate',
      'public key material is cacheable and must be revalidated after max-age (never no-store, never stale-while-revalidate)',
    );
    assert.notEqual(res.headers.get('cache-control'), 'no-store', 'the rest of the service is no-store; this route is not');
    assert.equal(res.headers.get('x-content-type-options'), 'nosniff');
    const etag = res.headers.get('etag');
    assert.match(String(etag), /^"[0-9a-f]{32}"$/, 'a content-derived, quoted ETag');

    // Revalidation is a bodyless 304 with the SAME cache policy: no second copy of the keys.
    const again = await fetch(`${ctx.base}/org/v1/keys`, { headers: { 'if-none-match': String(etag) } });
    assert.equal(again.status, 304);
    assert.equal(again.headers.get('cache-control'), 'public, max-age=300, must-revalidate');
    assert.equal(await again.text(), '');

    // ...and a request without the tag still gets the keys (the tag is an optimisation, not a gate).
    assert.equal((await fetch(`${ctx.base}/org/v1/keys`)).status, 200);

    // A write is refused with the contract's 405 + Allow, not silently ignored.
    const post = await ctx.call('POST', '/org/v1/keys', { token: ctx.leadToken, body: {} });
    assert.equal(post.status, 405);
    assert.equal(post.json.error, 'method_not_allowed');
    assert.equal(post.headers.get('allow'), 'GET, OPTIONS');
    assert.equal((await fetch(`${ctx.base}/org/v1/keys`, { method: 'OPTIONS' })).status, 204);

    // /org/v1/health keeps working and still names the signing slot it serves.
    const health = await ctx.call('GET', '/org/v1/health');
    assert.equal(health.status, 200);
    assert.equal(health.json.org_key_id, 1);
  });

  await t.test('key_id, pk_hex and src_id agree with each other and with the desk signing key', async () => {
    const res = await ctx.call('GET', '/org/v1/keys');
    const body = res.json;
    assert.ok(Array.isArray(body.keys), JSON.stringify(body));
    assert.equal(typeof body.server_time, 'number');
    assert.equal(body.server_time, ctx.nowSec(), 'server_time is the SERVER clock, like the device cursor');

    const active = body.keys.filter((k) => k.status === 'active');
    assert.equal(active.length, 1, 'exactly one key is active');
    const key = active[0];
    assert.equal(key.key_id, 1, 'the slot the desk signs with (ORG_SIGNING_KEY_ID)');
    assert.equal(key.pk_hex, DEMO_PK, 'the public half of the seed the server was booted with');
    // src_id is DERIVED: SHA-256(pk)[0..8], computed here from core/reports, not read from the response.
    assert.equal(key.src_id, hex(srcIdFor(Buffer.from(key.pk_hex, 'hex'))));
    assert.equal(key.src_id.length, 16);
    assert.equal(typeof key.created_ts, 'number');
    assert.ok(key.created_ts <= body.server_time);
    assert.deepEqual(Object.keys(key).sort(), ['created_ts', 'key_id', 'pk_hex', 'src_id', 'status']);

    // The tie-break travels with the keys: which ids this server is authoritative for, and which
    // rule a client applies when its own bundle disagrees. With the DEMO seed this deployment IS
    // the bundled demo key at id 1, so there is nothing to report as a collision.
    assert.deepEqual(body.authoritative_key_ids, [1], 'every served slot is authoritative');
    assert.equal(body.precedence, 'server_wins');
    assert.deepEqual(body.collisions, [], 'a desk that signs with the demo seed collides with nothing');
  });

  await t.test('a real desk announcement verifies against ONLY the served keys (and fails if tampered)', async () => {
    const frameHex = await publishAlert('Gate 3 is closed, use Gate 4');
    const served = (await ctx.call('GET', '/org/v1/keys')).json;
    // This is the whole phone contract in one line: build {key_id: pk_hex} from the response alone.
    const keyTable = Object.fromEntries(served.keys.map((k) => [k.key_id, k.pk_hex]));

    const verified = verifyAnnouncementFrame(frameHex, keyTable);
    assert.equal(verified.ok, true, `a desk-signed frame must verify against the fetched key ring: ${verified.reason}`);
    assert.equal(verified.keyId, 1);
    assert.equal(verified.kind, 'alert');
    assert.equal(verified.text, 'Gate 3 is closed, use Gate 4');

    // One flipped byte of the signature is rejected — the served key is doing real work.
    const bytes = Buffer.from(frameHex, 'hex');
    bytes[bytes.length - 1] ^= 0x01;
    assert.equal(verifyAnnouncementFrame(bytes.toString('hex'), keyTable).reason, 'signature');

    // A different key at the same slot is rejected earlier, on src_id (SPEC §5.1), not on the sig.
    const wrongKey = Buffer.from(keyFromSeed('11'.repeat(32)).publicKey).toString('hex');
    assert.equal(verifyAnnouncementFrame(frameHex, { 1: wrongKey }).reason, 'src_id');
    // An empty table is what a shipping build has today: nothing verifies.
    assert.equal(verifyAnnouncementFrame(frameHex, {}).reason, 'unknown_key');
  });

  await t.test('no secret material anywhere in the response or in the key table', async () => {
    const res = await ctx.call('GET', '/org/v1/keys');
    const text = JSON.stringify(res.json);

    // (1) The seed never appears — in any form the wire could carry it.
    assert.ok(!text.includes(DEMO_SEED), 'the signing seed must never appear in the response');
    assert.ok(!text.toLowerCase().includes(DEMO_SEED.toUpperCase().toLowerCase()));
    // (2) No field is named like a secret, at any depth.
    const walk = (value, path = '$') => {
      if (Array.isArray(value)) return value.forEach((v, i) => walk(v, `${path}[${i}]`));
      if (value && typeof value === 'object') {
        for (const [name, inner] of Object.entries(value)) {
          assert.doesNotMatch(name, /seed|priv|secret|scrypt|token/i, `${path}.${name} is a secret-shaped field name`);
          walk(inner, `${path}.${name}`);
        }
      }
    };
    walk(res.json);

    // (3) The stored table cannot leak either: the schema has no seed/private column at all.
    const columns = all(ctx.app.db, 'PRAGMA table_info(org_keys)').map((c) => c.name);
    assert.deepEqual(columns.sort(), ['created_ts', 'key_id', 'pk_hex', 'src_id', 'status']);
    for (const column of columns) assert.doesNotMatch(column, /seed|priv|secret/i);

    // (4) Every served pk really is a public key: the same bytes verify a frame the desk signed.
    const frameHex = await publishAlert('Water point moved to zone 7');
    const keyTable = Object.fromEntries(res.json.keys.map((k) => [k.key_id, k.pk_hex]));
    assert.equal(verifyAnnouncementFrame(frameHex, keyTable).ok, true);
  });

  await t.test('the guard itself: a seed-shaped field or a contradictory tie-break is refused', () => {
    const good = keysResponse({ entries: [keyRecord({ keyId: 1, pkHex: DEMO_PK, createdTs: T0 })], serverTime: T0 });
    assert.equal(good.keys.length, 1);
    assert.deepEqual(good.authoritative_key_ids, [1]);
    assert.equal(good.precedence, 'server_wins');
    assert.deepEqual(good.collisions, []);
    assert.throws(
      () => keysResponse({ entries: [{ ...good.keys[0], seed_hex: DEMO_SEED }], serverTime: T0 }),
      /secret-shaped field/,
      'a seed-shaped field must fail the response edge, not ship',
    );
    assert.throws(() => assertPublicKeyShape({ ...good, seed: DEMO_SEED }), /may not serve "seed"/);
    assert.throws(() => assertPublicKeyShape({ ...good, keys: [{ ...good.keys[0], src_id: '0'.repeat(16) }] }), /src_id does not match/);
    assert.throws(() => assertPublicKeyShape({ ...good, keys: [{ ...good.keys[0], status: 'retired' }] }), /exactly one key must be active/);
    // A tie-break that disagrees with keys[] is not a tie-break: a client would apply it to a slot
    // nothing serves, or resolve id 1 by a rule the payload contradicts.
    assert.throws(() => assertPublicKeyShape({ ...good, authoritative_key_ids: [1, 2] }), /authoritative_key_ids must name exactly/);
    assert.throws(() => assertPublicKeyShape({ ...good, authoritative_key_ids: [] }), /authoritative_key_ids must name exactly/);
    assert.throws(() => assertPublicKeyShape({ ...good, precedence: 'client_wins' }), /precedence must be "server_wins"/);
    assert.throws(() => assertPublicKeyShape({ ...good, collisions: [{ key_id: 1 }] }), /collisions must state the key_id 1 collision/);
  });
});

test('ORG-KEYS rotation: a retired key stays served, and a frame signed before the rotation still verifies', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'linkup-org-keys-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const dbPath = path.join(dir, 'org.db');

  // --- deploy #1: key_id 1, seed A -------------------------------------------------------------
  const A = await boot(t, { dbPath, signingSeedHex: DEMO_SEED, signingKeyId: 1 });
  const pkA = DEMO_PK;
  const published = await A.call('POST', '/org/v1/announcements', {
    token: A.leadToken,
    body: { kind: 'alert', text: 'Gate 3 is closed, use Gate 4', audience: { kind: 'all', zone_ids: [] }, expires_ts: A.nowSec() + 3600 },
  });
  assert.equal(published.status, 201, JSON.stringify(published.json));
  const oldFrameHex = published.json.frame_hex;
  const firstRing = (await A.call('GET', '/org/v1/keys')).json;
  assert.equal(firstRing.keys.length, 1);
  const keyACreatedTs = firstRing.keys[0].created_ts;
  A.app.server.close();
  A.app.close();

  // --- deploy #2: the desk is re-keyed to slot 2 with seed B, same database ---------------------
  const SEED_B = '4b1f7c1a2d3e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8';
  const pkB = Buffer.from(keyFromSeed(SEED_B).publicKey).toString('hex');
  const B = await boot(t, { dbPath, signingSeedHex: SEED_B, signingKeyId: 2, now: T0 + 1000 });

  const ring = (await B.call('GET', '/org/v1/keys')).json;
  assert.equal(ring.keys.length, 2, `both slots must be served: ${JSON.stringify(ring)}`);
  const [k1, k2] = ring.keys;
  assert.equal(k1.key_id, 1);
  assert.equal(k1.status, 'retired', 'the slot the desk no longer signs with is marked retired, not deleted');
  assert.equal(k1.pk_hex, pkA, 'the OLD public key is still served');
  assert.equal(k1.created_ts, keyACreatedTs, 'created_ts is "when this pk started being served", not the last restart');
  assert.equal(k2.key_id, 2);
  assert.equal(k2.status, 'active');
  assert.equal(k2.pk_hex, pkB);
  assert.equal(k2.src_id, hex(srcIdFor(Buffer.from(pkB, 'hex'))));

  // A phone that fetched NOTHING before the rotation can still verify the pre-rotation frame.
  const fetchedOnly = Object.fromEntries(ring.keys.map((k) => [k.key_id, k.pk_hex]));
  const old = verifyAnnouncementFrame(oldFrameHex, fetchedOnly);
  assert.equal(old.ok, true, `a rotated-away key must still verify historic frames: ${old.reason}`);
  assert.equal(old.keyId, 1);
  const flipped = Buffer.from(oldFrameHex, 'hex');
  flipped[flipped.length - 1] ^= 0x01;
  assert.equal(verifyAnnouncementFrame(flipped.toString('hex'), fetchedOnly).reason, 'signature');

  // The desk's own history agrees: the pre-rotation row is still "Signed", not unknown_key.
  const feed = await B.call('GET', '/org/v1/announcements', { token: B.leadToken });
  assert.equal(feed.status, 200);
  const row = feed.json.announcements.find((a) => a.id === published.json.id);
  assert.equal(row.verify.ok, true, `a pre-rotation announcement must keep verifying on the desk: ${JSON.stringify(row.verify)}`);
  assert.equal(row.verify.key_id, 1);

  // New frames are signed with the NEW slot, and they verify against the served ring too.
  const fresh = await B.call('POST', '/org/v1/announcements', {
    token: B.leadToken,
    body: { kind: 'alert', text: 'Stage 2 doors open', audience: { kind: 'all', zone_ids: [] }, expires_ts: B.nowSec() + 600 },
  });
  assert.equal(fresh.status, 201, JSON.stringify(fresh.json));
  const freshVerified = verifyAnnouncementFrame(fresh.json.frame_hex, fetchedOnly);
  assert.equal(freshVerified.ok, true, String(freshVerified.reason));
  assert.equal(freshVerified.keyId, 2, 'a new frame carries the active slot');
  B.app.server.close();
  B.app.close();
});

test('ORG-KEYS import: ORG_RETIRED_KEYS serves an old key half this host never held the seed for', async (t) => {
  // The realistic case: the desk was re-keyed on another host, and the old PUBLIC half is imported
  // so frames already on phones still verify. There is no seed here for the retired key.
  const retiredSeed = 'a1'.repeat(32);
  const retiredPk = Buffer.from(keyFromSeed(retiredSeed).publicKey).toString('hex');
  const ctx = await boot(t, { dbPath: ':memory:', retiredKeys: `5:${retiredPk}` });

  const ring = (await ctx.call('GET', '/org/v1/keys')).json;
  const served = Object.fromEntries(ring.keys.map((k) => [k.key_id, k]));
  assert.equal(Object.keys(served).length, 2);
  assert.equal(served[5].status, 'retired');
  assert.equal(served[5].pk_hex, retiredPk);
  assert.equal(served[5].src_id, hex(srcIdFor(Buffer.from(retiredPk, 'hex'))));

  // A frame that key signed BEFORE the rotation verifies on this host, from the fetched ring only.
  const oldFrame = buildAlertFrame({
    signingSeedHex: retiredSeed, keyId: 5, text: 'Old sign, still readable', createdAt: T0 - 600, ttlSec: 1800,
  }).frameHex;
  const keyTable = Object.fromEntries(ring.keys.map((k) => [k.key_id, k.pk_hex]));
  const verified = verifyAnnouncementFrame(oldFrame, keyTable);
  assert.equal(verified.ok, true, `an imported retired key must verify its frames: ${verified.reason}`);
  assert.equal(verified.keyId, 5);

  // Parsing rules: accepted spellings, and malformed input THROWS (a silently dropped retired key
  // means old frames stop verifying with no error anywhere).
  assert.deepEqual(parseRetiredKeys(`5:${retiredPk}`), [{ key_id: 5, pk_hex: retiredPk }]);
  assert.deepEqual(parseRetiredKeys(`5=${retiredPk}`), [{ key_id: 5, pk_hex: retiredPk }]);
  assert.deepEqual(parseRetiredKeys([{ key_id: 5, pk_hex: retiredPk.toUpperCase() }]), [{ key_id: 5, pk_hex: retiredPk }]);
  assert.deepEqual(parseRetiredKeys(''), []);
  assert.throws(() => parseRetiredKeys('5:zz'), /not key_id:pk_hex/);
  assert.throws(() => parseRetiredKeys(`9:${retiredPk}`), /outside 1\.\.8/);
  assert.throws(() => parseRetiredKeys('[{"key_id":5,"pk_hex":'), /JSON array did not parse/);
});

// =============================================================================================
// ORG-KEYS collision: key_id 1 is BOTH the live desk's slot and the slot DEBUG builds bundle the
// RFC 8032 demo key into. The response must make that unambiguous — which key wins, and what a
// client that guessed wrong actually observes.
// =============================================================================================

/** The live desk's public key (read-only from CT120; PUBLIC by design, the seed was never exposed). */
const LIVE_DESK_PK = 'fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b';
const LIVE_DESK_SRC_ID = '332fdabfc91856f6';
/** A desk seed that is NOT the demo seed — i.e. what every real deployment has. */
const DESK_SEED = '5f2b9c1e4d8a7b6c0d3e1a9f8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c';
const DESK_PK = Buffer.from(keyFromSeed(DESK_SEED).publicKey).toString('hex');

test('ORG-KEYS collision: the response cannot be misread as "key_id 1 is the demo key"', async (t) => {
  const ctx = await boot(t, { signingSeedHex: DESK_SEED, signingKeyId: 1 });

  const body = (await ctx.call('GET', '/org/v1/keys')).json;
  const [served] = body.keys;
  assert.equal(served.key_id, 1);
  assert.equal(served.pk_hex, DESK_PK, 'id 1 is the DESK key, because that is what this server signs with');
  assert.notEqual(served.pk_hex, DEBUG_BUNDLED_DEMO_KEY.pk_hex, 'and it is not the demo key a debug build bundles');
  assert.notEqual(served.src_id, DEBUG_BUNDLED_DEMO_KEY.src_id);

  // The response states the tie-break instead of leaving it to be inferred from two hex strings.
  // THE FIELD NAMES ARE THE CONTRACT (docs §6.4, worked example): both app teams key off them, so a
  // rename here must fail a test, not ship. `authoritative_key_ids` = the ids this server speaks for;
  // `precedence` = the rule; `collisions[].conflicts_with` = the exact bundled key being superseded.
  assert.deepEqual(
    Object.keys(body).sort(),
    ['authoritative_key_ids', 'collisions', 'keys', 'precedence', 'server_time'],
    'the top-level field set is the client contract and may not be renamed',
  );
  assert.deepEqual(body.authoritative_key_ids, [1]);
  assert.equal(body.precedence, 'server_wins');
  assert.equal(body.collisions.length, 1, JSON.stringify(body));
  const [collision] = body.collisions;
  assert.deepEqual(
    Object.keys(collision).sort(),
    ['bundled_pk_hex', 'bundled_src_id', 'conflicts_with', 'key_id', 'resolution', 'served_pk_hex', 'served_src_id'],
    'the collision field set is the client contract and may not be renamed',
  );
  assert.equal(collision.conflicts_with, 'debug_bundled_demo_key', 'the closed token a client branches on');
  assert.equal(collision.resolution, 'server_wins');
  assert.equal(collision.key_id, 1);
  assert.equal(collision.conflicts_with, 'debug_bundled_demo_key');
  assert.equal(collision.bundled_pk_hex, DEBUG_BUNDLED_DEMO_KEY.pk_hex);
  assert.equal(collision.bundled_src_id, DEBUG_BUNDLED_DEMO_KEY.src_id);
  assert.equal(collision.served_pk_hex, DESK_PK);
  assert.equal(collision.served_src_id, served.src_id);
  assert.equal(collision.resolution, 'server_wins');

  // Two clients, two outcomes — and the wrong one fails by NAME, not silently.
  const published = await ctx.call('POST', '/org/v1/announcements', {
    token: ctx.leadToken,
    body: { kind: 'alert', text: 'Gate 3 is closed, use Gate 4', audience: { kind: 'all', zone_ids: [] }, expires_ts: ctx.nowSec() + 600 },
  });
  assert.equal(published.status, 201, JSON.stringify(published.json));
  const frameHex = published.json.frame_hex;

  const misread = { 1: DEBUG_BUNDLED_DEMO_KEY.pk_hex }; // "I already have key 1: the demo key"
  assert.equal(verifyAnnouncementFrame(frameHex, misread).reason, 'src_id', 'the misreading build drops the desk frame on src_id');

  const correct = Object.fromEntries(body.keys.map((k) => [k.key_id, k.pk_hex])); // "the response wins"
  assert.deepEqual(correct, { 1: DESK_PK });
  assert.equal(verifyAnnouncementFrame(frameHex, correct).ok, true, 'the client that applies the stated precedence verifies');

  // A retired slot may carry a DISTINCT id (the escape hatch from the collision): re-key the desk to
  // slot 2 and keep slot 1 served as retired only when its pk is not the demo key.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'linkup-org-collision-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const dbPath = path.join(dir, 'org.db');
  const A = await boot(t, { dbPath, signingSeedHex: DESK_SEED, signingKeyId: 1 });
  A.app.server.close();
  A.app.close();
  const B = await boot(t, { dbPath, signingSeedHex: DESK_SEED, signingKeyId: 2, now: T0 + 60 });
  const ring = (await B.call('GET', '/org/v1/keys')).json;
  assert.deepEqual(ring.keys.map((k) => [k.key_id, k.status]), [[1, 'retired'], [2, 'active']]);
  assert.deepEqual(ring.authoritative_key_ids, [1, 2], 'every served slot is authoritative, retired slots included');
  assert.equal(ring.collisions.length, 1, 'the colliding slot is still the retired one at id 1');
  assert.equal(ring.collisions[0].served_pk_hex, DESK_PK);
  B.app.server.close();
  B.app.close();

  // The real deployment: the live desk key collides with the demo key at slot 1 (this is why the
  // demo phone showed nothing at the desk), and its src_id is the one CT120 reports.
  const live = keyRecord({ keyId: 1, pkHex: LIVE_DESK_PK, createdTs: T0 });
  assert.equal(live.src_id, LIVE_DESK_SRC_ID, 'SHA-256(pk)[0..8] of the live desk key, as recorded in ANNOUNCE-KEY-TRUST.md');
  const [liveCollision] = keyCollisions([live]);
  assert.equal(liveCollision.served_src_id, LIVE_DESK_SRC_ID);
  assert.equal(liveCollision.bundled_src_id, '21fe31dfa154a261');
  assert.equal(liveCollision.resolution, 'server_wins');
});
