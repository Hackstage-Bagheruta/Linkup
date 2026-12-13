/**
 * ANNOUNCE-E2E (task f02f3945): the missing proof that a DESK announcement reaches a DEVICE.
 *
 * The halves are already written and already tested against their own halves:
 *   - `POST /org/v1/announcements` (desk session) signs a BCAST frame  — server.test.mjs §defect 3,
 *     conformance.test.mjs §announcements;
 *   - `GET /device/v1/announcements` (device token, `?since=`, audience zones) serves that frame —
 *     server.mjs:1117;
 *   - `core/reports/report.mjs` has the 38-byte header codec and the Ed25519 verification bytes.
 *
 * What nobody had ever done is drive the whole path in one run and check that what a DEVICE token
 * pulls out of the feed is the very announcement the DESK published — the same text, the same signed
 * bytes. This file is that seam. It deliberately re-implements the phone-side decoder from docs/SPEC.md
 * §5.1/§5.3/§7.1 (only `node:crypto` + the core codec's shared bytes/`src_id` rules), because a check
 * that asks `announce.mjs` to verify what `announce.mjs` just built proves only self-consistency: a
 * bug in the payload layout would pass. `verifyAnnouncementFrame()` is asserted *alongside* the
 * independent decoder, so the two drifting apart is also loud.
 *
 * Asserted, in the order the task names them:
 *   1. text equality      desk `text` === device frame body, byte for byte, UTF-8 (non-ASCII included);
 *                         the desk response and the device feed carry the *identical* `frame_hex`.
 *   2. `since=` filtering a monotone cursor returns only what is newer, `?since=<future>` returns
 *                         nothing, and a junk/negative cursor is a 400 rather than a silent full feed.
 *   3. zone scoping       a broadcast reaches every reader; a zone-scoped alert reaches a reader inside
 *                         that zone and nobody else; the frame stays a BCAST either way.
 *   4. tamper rejection   one flipped byte anywhere the signature covers — body, ttl, created_at,
 *                         msg_id — is refused by BOTH decoders, and the flip really does change the
 *                         text (so a passing "tamper rejected" is not a vacuous no-op).
 *
 * Everything runs against one `createOrgServer()` on port 0 with an in-memory DB, a fake clock and a
 * stubbed heat uplink: no network, no device, no files written. Nothing here touches ios/ or android/.
 *
 *   node --test server/org/announce.e2e.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { REPORT_CONSTANTS, keyFromSeed, signedBytes, srcIdFor } from '../../core/reports/report.mjs';
import { ORG_CONSTANTS, createOrgServer, enrollSignedBytes } from './server.mjs';
import { verifyAnnouncementFrame } from './announce.mjs';

// ---------------------------------------------------------------------------------------------
// fixtures

/** The public test organizer key (`server.test.mjs` uses the same seed). The PK is derived, never
 *  copied: a seed/PK pair that drifts is exactly the kind of thing this file must catch. */
const ORG_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const ORG_PK = Buffer.from(keyFromSeed(ORG_SEED).publicKey).toString('hex');
const ORG_KEYS = Object.freeze({ 1: ORG_PK });
const T0 = 1_797_100_000;

const DESK_USER = 'mara.desk';
/**
 * A FIXTURE password, never a real one: `boot()` is an in-memory server and `deskSession()` creates this
 * account itself (`POST /org/v1/users`), so the string only has to match itself. The live desk password was
 * committed here by mistake and is now on origin; it must never come back into a repo file.
 */
const DESK_PASS = 'fixture-desk-pass-not-live';
const BOOTSTRAP_TOKEN = 'announce-e2e-bootstrap-lead-0123456789';

const hex = (buf) => Buffer.from(buf).toString('hex');
const b64 = (frameHex) => Buffer.from(frameHex, 'hex').toString('base64');

// ---------------------------------------------------------------------------------------------
// the phone-side decoder (docs/SPEC.md §5.1 header, §5.3 BCAST payload, §7.1 signed bytes)

/**
 * Verify and decode an announcement frame the way a handset does, independently of `announce.mjs`.
 *
 * Every offset is the SPEC's, not the server's: §5.1 header is 38 bytes, §5.3 BCAST payload is
 * `key_id | kind | UTF-8 body` with `payload_len` 3..394, §7.1 signs header(hop_count forced 0) ||
 * payload and requires `src_id == SHA-256(pk)[0..8]`.
 *
 * @returns {{ok:true, ...}|{ok:false, reason:string}}
 */
function decodeLikeAPhone(frameHex, orgKeys = ORG_KEYS) {
  if (typeof frameHex !== 'string' || frameHex === '' || !/^(?:[0-9a-f]{2})+$/.test(frameHex)) {
    return { ok: false, reason: 'frame_hex' };
  }
  const f = Buffer.from(frameHex, 'hex');
  const SIG = REPORT_CONSTANTS.signatureLen; // 64
  if (f.length < 38 + 3 + SIG) return { ok: false, reason: 'length' };
  if (f[0] !== REPORT_CONSTANTS.frameVersion) return { ok: false, reason: 'version' };
  if (f[1] !== REPORT_CONSTANTS.typeBcast) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const maxHops = f[4];
  if (maxHops > REPORT_CONSTANTS.maxHops) return { ok: false, reason: 'max_hops' };
  if (hopCount > maxHops) return { ok: false, reason: 'hop_count' };
  const payloadLen = f.readUInt16BE(36);
  const traceEnd = 38 + 8 * hopCount;
  if (f.length !== traceEnd + payloadLen + SIG) return { ok: false, reason: 'length' };
  // §5.1: dst_id MUST be BROADCAST_ID iff type is BCAST — that is how a phone tells an announcement
  // from a directed frame before it even looks at the payload.
  if (f.subarray(28, 36).toString('hex') !== REPORT_CONSTANTS.broadcastId) return { ok: false, reason: 'dst_id' };
  const srcHex = f.subarray(20, 28).toString('hex');
  if (srcHex === '0000000000000000' || srcHex === 'ffffffffffffffff') return { ok: false, reason: 'src_id_reserved' };
  if (payloadLen < 3 || payloadLen > 394) return { ok: false, reason: 'payload_len' };

  const payload = f.subarray(traceEnd, traceEnd + payloadLen);
  const sig = f.subarray(traceEnd + payloadLen);
  const keyId = payload[0];
  const kindByte = payload[1];
  if (keyId === REPORT_CONSTANTS.selfSignedKeyId || keyId > 8) return { ok: false, reason: 'key_id' };
  if (kindByte !== 0x01 && kindByte !== 0x02) return { ok: false, reason: 'unknown_kind' };
  const body = payload.subarray(2);
  if (body.length < 1 || body.length > (kindByte === 0x01 ? 200 : 392)) return { ok: false, reason: 'payload_len' };

  const pkHex = orgKeys[keyId];
  if (!pkHex) return { ok: false, reason: 'unknown_key' };
  const pk = Buffer.from(pkHex, 'hex');
  // §7.1 verification MUST also check src_id == first 8 bytes of SHA-256(pk). Computed here from the
  // hash directly AND cross-checked against the core codec's `srcIdFor` by the caller.
  const derivedSrcId = crypto.createHash('sha256').update(pk).digest().subarray(0, 8);
  if (derivedSrcId.toString('hex') !== srcHex) return { ok: false, reason: 'src_id' };

  // §7.1 signed bytes: the 38-byte header with hop_count (offset 3) forced to 0x00, then the payload.
  const signedHeader = Buffer.from(f.subarray(0, 38));
  signedHeader[3] = 0x00;
  const signed = Buffer.concat([signedHeader, payload]);
  let verified = false;
  try {
    verified = crypto.verify(
      null,
      signed,
      crypto.createPublicKey({
        key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pk]),
        format: 'der',
        type: 'spki',
      }),
      sig,
    );
  } catch {
    verified = false;
  }
  if (!verified) return { ok: false, reason: 'signature' };

  const text = body.toString('utf8');
  return {
    ok: true,
    keyId,
    kindByte,
    kind: kindByte === 0x01 ? 'alert' : 'stage',
    body,
    text,
    json: kindByte === 0x02 ? JSON.parse(text) : null,
    msgId: f.subarray(6, 14).toString('hex'),
    createdAt: f.readUInt32BE(14),
    ttlSec: f.readUInt16BE(18),
    srcId: srcHex,
    dstId: f.subarray(28, 36).toString('hex'),
    hopCount,
    frameBytes: f.length,
    /** The two derivations of the signed preimage must agree, or the codec itself has drifted. */
    signedMatchesCoreCodec: signed.equals(signedBytes(f.subarray(0, 38), payload)),
    srcIdMatchesCoreCodec: srcIdFor(pk).toString('hex') === srcHex,
  };
}

/** Flip one byte of a hex frame. The only way to test rejection is to actually change the bytes. */
function withByte(frameHex, byteIndex, value) {
  const f = Buffer.from(frameHex, 'hex');
  const at = byteIndex < 0 ? f.length + byteIndex : byteIndex;
  f[at] = value;
  return f.toString('hex');
}

/**
 * Invert one byte of a hex frame (`^ 0xFF`, so the result always differs).
 *
 * Use this — never a fixed value — on bytes whose content is RANDOM per frame (`msg_id` is 8 random
 * bytes, the signature is Ed25519 output): a fixed replacement silently becomes a no-op ~1/256 of the
 * time, and a tamper case that mutates nothing is a test that passes without testing. That flake was
 * observed once before this helper existed.
 */
function flipByte(frameHex, byteIndex) {
  const f = Buffer.from(frameHex, 'hex');
  const at = byteIndex < 0 ? f.length + byteIndex : byteIndex;
  f[at] ^= 0xff;
  return f.toString('hex');
}

// ---------------------------------------------------------------------------------------------
// harness

/**
 * One org server per subtest: in-memory DB, port 0, fake clock, stubbed heat uplink (the heat proxy is
 * never the subject here and must not reach the network).
 */
async function boot(t) {
  let clock = T0;
  const app = createOrgServer({
    port: 0,
    dbPath: ':memory:',
    signingSeedHex: ORG_SEED,
    deskToken: BOOTSTRAP_TOKEN,
    now: () => clock,
    log: () => {},
    heatProxy: {
      get: async () => ({ ok: false, body: { error: 'heatmap_unavailable' }, cached: false }),
      status: () => ({ baseUrl: 'stub' }),
    },
  });
  const { port } = await app.start();
  t.after(() => {
    app.server.close();
    app.close();
  });
  const base = `http://127.0.0.1:${port}`;

  const call = async (method, path, { body, token } = {}) => {
    const res = await fetch(base + path, {
      method,
      headers: {
        ...(body === undefined ? {} : { 'content-type': 'application/json' }),
        ...(token ? { authorization: `Bearer ${token}` } : {}),
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const text = await res.text();
    let json = null;
    try {
      json = text ? JSON.parse(text) : null;
    } catch {
      json = text;
    }
    return { status: res.status, json };
  };

  return { call, advance: (sec) => { clock += sec; }, nowSec: () => clock };
}

/**
 * A real desk session, not the bootstrap token: `POST /org/v1/users` (lead-only) creates the demo
 * account and `POST /org/v1/session` returns the organizer bearer the desk UI actually holds.
 */
async function deskSession(ctx, { username = DESK_USER, password = DESK_PASS } = {}) {
  const created = await ctx.call('POST', '/org/v1/users', {
    token: BOOTSTRAP_TOKEN,
    body: { username, password, role: 'organizer' },
  });
  assert.equal(created.status, 204, `desk account creation: ${created.status} ${JSON.stringify(created.json)}`);
  const login = await ctx.call('POST', '/org/v1/session', { body: { user: username, pass: password } });
  assert.equal(login.status, 200, `desk sign-in: ${login.status} ${JSON.stringify(login.json)}`);
  assert.equal(login.json.username, username);
  assert.equal(login.json.role, 'organizer');
  assert.equal(login.json.key_id, 1, 'the session reports the organizer key the frames will be signed with');
  assert.match(login.json.token, /^[0-9a-f]{64}$/);
  return login.json.token;
}

/** Enroll a synthetic install and return its device bearer (the install pubkey hex, spec v2 §5.0). */
async function enrollInstall(ctx, seedHex = crypto.randomBytes(32).toString('hex')) {
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const pk = Buffer.from(publicKey).toString('hex');
  const sig = hex(crypto.sign(null, enrollSignedBytes(pk), privateKey));
  const res = await ctx.call('POST', '/device/v1/enroll', { body: { install_pubkey: pk, sig } });
  assert.equal(res.status, 201, `device enroll: ${res.status} ${JSON.stringify(res.json)}`);
  assert.equal(res.json.token_kind, 'install_pubkey');
  return { token: res.json.device_token, pk };
}

const byId = (feed, id) => (feed.json.announcements ?? []).find((a) => a.id === id);

// ---------------------------------------------------------------------------------------------
// 1. desk -> device: the same announcement, the same bytes, the same text

test('ANNOUNCE-E2E: a desk session publishes, a device token reads back the identical signed frame', async (t) => {
  const ctx = await boot(t);
  const deskToken = await deskSession(ctx);
  const device = await enrollInstall(ctx);

  // Non-ASCII on purpose: byte equality across UTF-8 is the property that breaks first when something
  // re-encodes or re-serialises the body between the desk and the phone.
  const TEXT = 'Atenție: poarta 3 este închisă — folosiți poarta 4 🚧';
  const published = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken,
    body: { kind: 'alert', text: TEXT, audience: { kind: 'zones', zone_ids: [3] }, priority: 1 },
  });
  assert.equal(published.status, 201, `desk publish: ${published.status} ${JSON.stringify(published.json)}`);
  assert.equal(published.json.kind, 'alert');
  assert.equal(published.json.text, TEXT, 'the desk response echoes the text it signed');
  assert.deepEqual(published.json.audience, { kind: 'zones', zone_ids: [3] });
  assert.equal(published.json.priority, 1);

  const feed = await ctx.call('GET', '/device/v1/announcements', { token: device.token });
  assert.equal(feed.status, 200, `device feed: ${feed.status} ${JSON.stringify(feed.json)}`);
  const row = byId(feed, published.json.id);
  assert.ok(row, `the device feed must carry ${published.json.id}; got ${JSON.stringify((feed.json.announcements ?? []).map((a) => a.id))}`);

  // THE LINK: one frame, published once, offered by two different auth realms. If the device route
  // ever re-signs, re-encodes or drops the body, these three assertions are what goes red.
  assert.equal(row.frame_hex, published.json.frame_hex, 'desk response and device feed must carry the same frame_hex');
  assert.equal(row.signed_frame_b64, published.json.signed_frame_b64, 'and the same base64 view of it');
  assert.equal(row.signed_frame_b64, b64(row.frame_hex), 'signed_frame_b64 is exactly base64(frame_hex)');
  assert.equal(row.msg_id, published.json.id, 'the row id IS the frame msg_id');

  // TEXT EQUALITY, proven by an independent decoder, on the bytes the DEVICE received.
  const decoded = decodeLikeAPhone(row.frame_hex);
  assert.equal(decoded.ok, true, `the device's frame must verify: ${decoded.reason}`);
  assert.equal(decoded.text, TEXT, 'the text a phone decodes must equal the text the desk published');
  assert.ok(decoded.body.equals(Buffer.from(TEXT, 'utf8')), 'and be byte-identical UTF-8, not merely equal as strings');
  assert.equal(decoded.kind, 'alert');
  assert.equal(decoded.kindByte, 0x01, 'an alert is payload kind 0x01 (SPEC §5.3)');
  assert.equal(decoded.keyId, 1, 'signed with the organizer key the desk session reported');
  assert.equal(decoded.msgId, published.json.id);
  assert.equal(decoded.createdAt, ctx.nowSec(), "the frame carries the DESK's clock, not the fetch time");
  assert.equal(decoded.srcId, srcIdFor(Buffer.from(ORG_PK, 'hex')).toString('hex'), 'src_id is SHA-256(org_pk)[0..8]');
  assert.equal(decoded.dstId, REPORT_CONSTANTS.broadcastId, 'an announcement is a BCAST');
  assert.equal(decoded.signedMatchesCoreCodec, true, 'the independent preimage derivation equals core/reports signedBytes()');
  assert.equal(decoded.srcIdMatchesCoreCodec, true, 'the independent src_id derivation equals core/reports srcIdFor()');

  // The module that built the frame must agree with the independent decoder — a drift between the two
  // implementations is a bug in one of them, so it is asserted rather than assumed.
  const crossCheck = verifyAnnouncementFrame(row.frame_hex, ORG_KEYS);
  assert.equal(crossCheck.ok, true, `announce.mjs disagrees with the SPEC decoder: ${crossCheck.reason}`);
  assert.equal(crossCheck.text, decoded.text);
  assert.equal(crossCheck.msgId, decoded.msgId);
  assert.equal(crossCheck.ttlSec, decoded.ttlSec);

  // The server chose the TTL (spec v2 §6.1/§9) and both views of it agree with the signed bytes.
  assert.equal(decoded.ttlSec, ORG_CONSTANTS.announcementTtlSec, 'the desk did not choose the TTL: the server did');
  assert.equal(published.json.ttl_sec, decoded.ttlSec);
  assert.equal(row.ttl_sec, decoded.ttlSec);
  assert.equal(row.expires_ts, decoded.createdAt + decoded.ttlSec);

  // A stage update (kind 0x02) crosses the same seam: its JSON body must survive verbatim too.
  const stagePayload = { stage: 'Main', act: 'Halo', next: 'Garden', queue_min: 12, crowd: 3 };
  const stage = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken,
    body: { type: 'stage_update', ...stagePayload },
  });
  assert.equal(stage.status, 201, JSON.stringify(stage.json));
  const stageFeed = await ctx.call('GET', '/device/v1/announcements', { token: device.token });
  const stageRow = byId(stageFeed, stage.json.id);
  assert.ok(stageRow, 'the stage update reaches the device too');
  const stageDecoded = decodeLikeAPhone(stageRow.frame_hex);
  assert.equal(stageDecoded.ok, true, stageDecoded.reason);
  assert.equal(stageDecoded.kindByte, 0x02);
  assert.deepEqual(stageDecoded.json, stagePayload, 'the §5.4 JSON a phone parses is the JSON the desk sent');

  // The two auth realms are genuinely separate: neither token works on the other's surface. Without
  // this, "the device read it back" could be the desk reading its own row with a token that happens to
  // be accepted anywhere.
  assert.equal((await ctx.call('POST', '/org/v1/announcements', { token: device.token, body: { kind: 'alert', text: 'device written' } })).status, 401);
  assert.equal((await ctx.call('GET', '/device/v1/announcements', { token: deskToken })).status, 401);
  assert.equal((await ctx.call('GET', '/device/v1/announcements')).status, 401, 'no bearer, no feed');
});

// ---------------------------------------------------------------------------------------------
// 2. `?since=` filtering

test('ANNOUNCE-E2E: ?since= is a monotone cursor — newer only, future empty, junk refused', async (t) => {
  const ctx = await boot(t);
  const deskToken = await deskSession(ctx);
  const device = await enrollInstall(ctx);

  const first = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken, body: { kind: 'alert', text: 'first: gates open' },
  });
  assert.equal(first.status, 201);
  ctx.advance(1); // one second, so the two announcements cannot share a created_at

  const beforeSecond = await ctx.call('GET', '/device/v1/announcements', { token: device.token });
  assert.equal(beforeSecond.status, 200);
  assert.equal(beforeSecond.json.server_time, ctx.nowSec(), 'server_time is the server clock a phone must store as its cursor');
  const cursor = beforeSecond.json.server_time;
  assert.ok(byId(beforeSecond, first.json.id), 'the first announcement is in the un-filtered feed');

  const second = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken, body: { kind: 'alert', text: 'second: main stage changeover' },
  });
  assert.equal(second.status, 201);
  ctx.advance(1);

  const delta = await ctx.call('GET', `/device/v1/announcements?since=${cursor}`, { token: device.token });
  assert.equal(delta.status, 200);
  assert.ok(byId(delta, second.json.id), 'a reader at the cursor must receive the new announcement');
  assert.equal(byId(delta, first.json.id), undefined, 'and must NOT receive the one it already had (created_at < since)');
  assert.equal(delta.json.announcements.length, 1, `only the delta, got ${JSON.stringify(delta.json.announcements.map((a) => a.id))}`);

  // Boundary, stated out loud because it is the documented `created_at >= since` rule: a cursor equal
  // to the announcement's own second re-delivers it, and a phone dedups on msg_id (§6.1) rather than
  // on the server hiding it.
  const atBoundary = await ctx.call('GET', `/device/v1/announcements?since=${second.json.created_at}`, { token: device.token });
  assert.deepEqual(atBoundary.json.announcements.map((a) => a.id), [second.json.id]);

  // A cursor in the future is empty, not "everything" — the failure that would replay an old alert
  // onto a handset with a wrong clock.
  const future = await ctx.call('GET', `/device/v1/announcements?since=${ctx.nowSec() + 3600}`, { token: device.token });
  assert.equal(future.status, 200);
  assert.deepEqual(future.json.announcements, []);

  // Negative controls: a cursor the route cannot trust is a 400, never a silent full feed.
  for (const bad of ['-1', 'abc', 'NaN', '1e999']) {
    const res = await ctx.call('GET', `/device/v1/announcements?since=${bad}`, { token: device.token });
    assert.equal(res.status, 400, `?since=${bad} must be rejected, got ${res.status} ${JSON.stringify(res.json)}`);
    assert.equal(res.json.error, 'invalid_since');
  }

  // since=0 is "everything", and the desk history agrees on the same set — the two surfaces must not
  // disagree about what has been published.
  const all = await ctx.call('GET', '/device/v1/announcements?since=0', { token: device.token });
  const history = await ctx.call('GET', '/org/v1/announcements?since=0', { token: deskToken });
  assert.equal(history.status, 200);
  assert.deepEqual(
    all.json.announcements.map((a) => a.id).sort(),
    [first.json.id, second.json.id].sort(),
    'the device feed since=0 lists exactly the two published announcements',
  );
  const deskIds = history.json.announcements.map((a) => a.id);
  for (const id of all.json.announcements.map((a) => a.id)) {
    assert.ok(deskIds.includes(id), `device feed id ${id} must also be in the desk history`);
  }
  // Same ids, same bytes on both surfaces.
  for (const row of all.json.announcements) {
    const deskRow = history.json.announcements.find((a) => a.id === row.id);
    assert.equal(row.frame_hex, deskRow.frame_hex, `desk history and device feed disagree on the bytes of ${row.id}`);
  }
});

// ---------------------------------------------------------------------------------------------
// 3. audience zone scoping

test('ANNOUNCE-E2E: zone scoping is a reader filter — broadcast to all, zone alert only inside its zone', async (t) => {
  const ctx = await boot(t);
  const deskToken = await deskSession(ctx);
  const outside7 = await enrollInstall(ctx);
  const inside7 = await enrollInstall(ctx);

  const broadcast = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken, body: { kind: 'alert', text: 'gates open for everyone' },
  });
  assert.equal(broadcast.status, 201);
  assert.deepEqual(broadcast.json.audience, { kind: 'all', zone_ids: [] }, 'no audience means everyone');

  const zoned = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken, body: { kind: 'alert', text: 'water point in zone 7 is dry', audience: { kind: 'zones', zone_ids: [7] } },
  });
  assert.equal(zoned.status, 201);
  assert.deepEqual(zoned.json.audience, { kind: 'zones', zone_ids: [7] });

  const B = broadcast.json.id;
  const Z = zoned.json.id;

  // A reader standing outside zone 7 must not see the zone 7 alert, and must still see the broadcast.
  for (const q of ['?zone=3', '?zone=0', '?zone=999']) {
    const res = await ctx.call('GET', `/device/v1/announcements${q}`, { token: outside7.token });
    assert.equal(res.status, 200, `${q} -> ${res.status}`);
    const ids = res.json.announcements.map((a) => a.id);
    assert.ok(ids.includes(B), `${q} must still deliver the broadcast, got ${JSON.stringify(ids)}`);
    assert.equal(ids.includes(Z), false, `${q} leaked the zone 7 alert: ${JSON.stringify(ids)}`);
  }

  // Inside zone 7 (all three documented spellings) both arrive.
  for (const q of ['?zone=7', '?zone_id=7', '?zones=3,7']) {
    const res = await ctx.call('GET', `/device/v1/announcements${q}`, { token: inside7.token });
    assert.equal(res.status, 200, `${q} -> ${res.status}`);
    const ids = res.json.announcements.map((a) => a.id);
    assert.ok(ids.includes(Z), `${q} must deliver the zone 7 alert, got ${JSON.stringify(ids)}`);
    assert.ok(ids.includes(B), `${q} must also deliver the broadcast, got ${JSON.stringify(ids)}`);
  }

  // No zone parameter at all = no filtering (the reader has not told us where it is).
  const unfiltered = await ctx.call('GET', '/device/v1/announcements', { token: outside7.token });
  assert.deepEqual(unfiltered.json.announcements.map((a) => a.id).sort(), [B, Z].sort());

  // Scoping is routing only: the frame a zone-7 reader gets is the same BCAST byte for byte, and its
  // text is intact. A filter that also rewrote the frame would break the signature.
  const inZone = await ctx.call('GET', '/device/v1/announcements?zone=7', { token: inside7.token });
  const zonedRow = byId(inZone, Z);
  assert.equal(zonedRow.frame_hex, zoned.json.frame_hex, 'zone filtering must not touch the signed bytes');
  const decodedZoned = decodeLikeAPhone(zonedRow.frame_hex);
  assert.equal(decodedZoned.ok, true, decodedZoned.reason);
  assert.equal(decodedZoned.text, 'water point in zone 7 is dry');
  assert.equal(decodedZoned.dstId, REPORT_CONSTANTS.broadcastId, 'a zone-scoped announcement is still a BCAST');
  assert.deepEqual(zonedRow.audience, { kind: 'zones', zone_ids: [7] }, 'the audience travels in the DTO, not in the signed payload');

  // And the audience is NOT inside the signed body: the frame is the same shape a broadcast has, so a
  // phone that ignores the DTO still renders the text (which is why scoping must be enforced here).
  assert.equal(zonedRow.frame_hex.length, broadcast.json.frame_hex.length - 'gates open for everyone'.length * 2 + 'water point in zone 7 is dry'.length * 2);

  // A zone the route cannot parse is a 400, not "unfiltered".
  for (const bad of ['abc', '7,x', '-1']) {
    const res = await ctx.call('GET', `/device/v1/announcements?zone=${bad}`, { token: inside7.token });
    assert.equal(res.status, 400, `?zone=${bad} must be rejected, got ${res.status} ${JSON.stringify(res.json)}`);
    assert.equal(res.json.error, 'invalid_zone');
  }
});

// ---------------------------------------------------------------------------------------------
// 4. tamper rejection

test('ANNOUNCE-E2E: a single flipped signed byte is refused, and the flip really does change the text', async (t) => {
  const ctx = await boot(t);
  const deskToken = await deskSession(ctx);
  const device = await enrollInstall(ctx);

  const TEXT = 'Gate 3 closed, use Gate 4';
  const published = await ctx.call('POST', '/org/v1/announcements', {
    token: deskToken, body: { kind: 'alert', text: TEXT },
  });
  assert.equal(published.status, 201);
  const frame = published.json.frame_hex;

  // Baseline: the untouched frame verifies with both decoders.
  const clean = decodeLikeAPhone(frame);
  assert.equal(clean.ok, true, clean.reason);
  assert.equal(clean.text, TEXT);

  // Offsets from SPEC §5.1 (header) and §5.3 (payload). hop_count is 0, so payload starts at 38.
  const PAYLOAD = 38;
  const TEXT_AT = PAYLOAD + 2;         // key_id(0) | kind(1) | body
  // [label, mutated frame, SPEC reason, and — where the server-side verifier legitimately differs —
  //  the reason it gives instead. Nothing is excused from *rejecting*; only the word may differ.
  //  `withByte` is used only where the target byte is deterministic (fixed text, key_id 1, kind 0x01,
  //  dst_id ff..ff, ttl 1800); `flipByte` wherever the byte is random per frame.
  const cases = [
    ['body byte', withByte(frame, TEXT_AT, 'N'.charCodeAt(0)), 'signature'],
    ['last body byte', withByte(frame, TEXT_AT + TEXT.length - 1, 0x21), 'signature'],
    ['ttl_sec (18..19)', withByte(frame, 19, 0xff), 'signature'],
    ['created_at (14..17)', withByte(frame, 15, 0x01), 'signature'],
    ['msg_id (6..13)', flipByte(frame, 6), 'signature'],
    ['hop_count (3)', withByte(frame, 3, 0x01), 'length'],
    ['src_id (20..27)', flipByte(frame, 20), 'src_id', 'src_id'],
    ['key_id = 0', withByte(frame, PAYLOAD, 0x00), 'key_id'],
    ['key_id = 2 (no such key)', withByte(frame, PAYLOAD, 0x02), 'unknown_key'],
    ['kind = 0x05 (RESOLVE)', withByte(frame, PAYLOAD + 1, 0x05), 'unknown_kind'],
    // DIVERGENCE, found by this test (reported, deliberately not "fixed" here — changing verifier
    // semantics is a server change, not part of the proof): SPEC §5.1/§5.3 require "dst_id MUST be
    // BROADCAST_ID if and only if type is BCAST, else drop", and the phone decoder below applies it
    // before touching the payload. `announce.mjs` `verifyAnnouncementFrame()` has no dst_id check at
    // all, so it only catches this flip because dst_id sits inside the signed header. Harmless today
    // (only the org server signs, and it always sets the broadcast id), but the check is missing, so
    // the reason is pinned here: if someone adds it, this line tells them to update the note.
    ['dst_id (28..35)', withByte(frame, 28, 0x00), 'dst_id', 'signature'],
    ['signature byte', flipByte(frame, -1), 'signature'],
  ];

  for (const [label, tampered, expected, serverExpected] of cases) {
    assert.notEqual(tampered, frame, `${label}: the mutation must actually change the bytes`);
    const mine = decodeLikeAPhone(tampered);
    assert.equal(mine.ok, false, `${label}: an independent decoder accepted a tampered frame`);
    assert.equal(mine.reason, expected, `${label}: expected ${expected}, got ${mine.reason}`);
    const theirs = verifyAnnouncementFrame(tampered, ORG_KEYS);
    assert.equal(theirs.ok, false, `${label}: announce.mjs accepted a tampered frame`);
    assert.equal(
      theirs.reason,
      serverExpected ?? expected,
      `${label}: the two decoders disagree (${theirs.reason} vs ${serverExpected ?? expected})`,
    );
  }

  // The rejection is not vacuous: flipping the first body byte really does produce a different text,
  // i.e. the frame that got refused was a *different announcement*, not the same one re-labelled.
  const flippedText = Buffer.from(withByte(frame, TEXT_AT, 'H'.charCodeAt(0)), 'hex').subarray(TEXT_AT, TEXT_AT + TEXT.length).toString('utf8');
  assert.notEqual(flippedText, TEXT, 'the tampered payload must decode to different text');
  assert.equal(flippedText, 'H' + TEXT.slice(1));

  // Truncating the last byte (a dropped BLE chunk) is a length rejection, and a longer frame too.
  const short = frame.slice(0, -2);
  assert.equal(decodeLikeAPhone(short).ok, false);
  assert.equal(decodeLikeAPhone(short).reason, 'length');
  assert.equal(decodeLikeAPhone(frame + '00').reason, 'length');
  assert.equal(decodeLikeAPhone('zz' + frame.slice(2)).reason, 'frame_hex');

  // Key binding: the same bytes against a DIFFERENT organizer key is not "valid for another key" — the
  // src_id no longer matches the key, which is exactly how an attacker's re-signed frame is caught.
  const otherPk = Buffer.from(keyFromSeed('11'.repeat(32)).publicKey).toString('hex');
  const foreign = decodeLikeAPhone(frame, { 1: otherPk });
  assert.equal(foreign.ok, false);
  assert.equal(foreign.reason, 'src_id');
  assert.equal(decodeLikeAPhone(frame, {}).reason, 'unknown_key', 'an unknown key_id is never trusted');

  // Nothing above disturbed the published frame: the feed still serves the pristine bytes, twice.
  const again = await ctx.call('GET', '/device/v1/announcements', { token: device.token });
  const row = byId(again, published.json.id);
  assert.equal(row.frame_hex, frame, 'the served frame is stable across fetches (a phone may pin it)');
  assert.equal(decodeLikeAPhone(row.frame_hex).text, TEXT, 'and still decodes to the published text');
});
