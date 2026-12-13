/**
 * DEVICE-ENROLL-IOS: the wire proof. `POST /device/v1/enroll` (docs/ops/ORGANIZER-PLATFORM.md §5.0) as the
 * SHIPPED handler in `server/org/server.mjs` implements it, exercised against the repo's own `createOrgServer`.
 *
 * Why this file exists next to `tools/ios/device_enroll_pure_tests.sh`: the Swift harness runs the enrollment
 * logic on Linux (no Xcode, no CryptoKit, no device), so it can prove the bytes but it can never prove that a
 * server ACCEPTS them. This file closes exactly that gap — the same `fixtures/device-enroll-v1.json` the Swift
 * test builds byte for byte is POSTed here, verbatim, at a real `/device/v1/enroll` route:
 *
 *   1. `server/org/server.mjs`'s own `enrollTimedSignedBytes(ts, pubkey)` is the fixture's `preimage_hex`
 *      (so the 56-byte RULED layout is not re-derived independently on two sides);
 *   2. the fixture's `request_body` is what the Swift `DeviceEnrollment.requestBody` builds from
 *      (install_pubkey, ts, sig_hex) — asserted on the Swift side;
 *   3. that request is accepted with the frozen 201, and the bearer it names then reads a REAL signed
 *      announcement on the first poll, which is the whole point of the task: a fresh install that could not
 *      enroll never received one.
 *
 * Everything is local and fake-fire-by-default: the server is created here with an in-memory database on
 * 127.0.0.1, the clock is pinned to the fixture's `ts`, and no origin is ever guessed or configured.
 *
 *   node --test tools/ios/device_enroll_wire.test.mjs
 *   node tools/ios/device_enroll_wire.test.mjs --emit    # prints the fixture this test pins
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { createOrgServer, enrollTimedSignedBytes, ORG_CONSTANTS } from '../../server/org/server.mjs';
import { one } from '../../server/org/db.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const FIXTURE_PATH = path.join(REPO, 'fixtures/device-enroll-v1.json');
const FIXTURE = JSON.parse(fs.readFileSync(FIXTURE_PATH, 'utf8'));

/** The published derivation of the fixture's install key. The private half is never stored in the repo. */
const KEY_INFO = 'linkup-device-enroll-fixture-v1';
/** `ORG_SIGNING_SEED_HEX`-shaped organizer key for the desk half; RFC 8032 TEST 1, public test data only. */
const ORG_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const DESK_TOKEN = 'wire-test-bootstrap-lead-token-0123456789';

const hex = (buf) => Buffer.from(buf).toString('hex');

/** The fixture's install key pair: Ed25519 seeded from `sha256(KEY_INFO)`. */
function installKey() {
  const seed = crypto.createHash('sha256').update(KEY_INFO, 'utf8').digest();
  const pkcs8 = Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), seed]);
  const privateKey = crypto.createPrivateKey({ key: pkcs8, format: 'der', type: 'pkcs8' });
  const spki = crypto.createPublicKey(privateKey).export({ type: 'spki', format: 'der' });
  return { privateKey, pubkeyHex: hex(spki.subarray(spki.length - 32)) };
}

function enrollBody({ pubkeyHex, ts, sigHex }) {
  return `{"install_pubkey":"${pubkeyHex}","sig":"${sigHex}","ts":${ts}}`;
}

/** The 201 the RULED handler answers: the bearer IS the install pubkey, and no `token` is minted. */
function enrolledBody(pubkeyHex) {
  return `{"enrolled":true,"install_pubkey":"${pubkeyHex}","device_token":"${pubkeyHex}","token_kind":"install_pubkey"}`;
}

/** A loopback org server with an in-memory db, a pinned clock and a stub heat proxy (no upstream, no network). */
async function startOrg({ now }) {
  const app = createOrgServer({
    port: 0,
    dbPath: ':memory:',
    signingSeedHex: ORG_SEED,
    deskToken: DESK_TOKEN,
    now: () => now,
    log: () => {},
    heatProxy: { get: async () => ({ ok: false, body: null }), status: () => ({ baseUrl: 'stub' }) },
  });
  const { port } = await app.start();
  return {
    app,
    base: `http://127.0.0.1:${port}`,
    close: () => {
      app.server.close();
      app.close();
    },
  };
}

async function postJson(base, pathname, body, { bearer } = {}) {
  const headers = { 'content-type': 'application/json' };
  if (bearer) headers.authorization = `Bearer ${bearer}`;
  const res = await fetch(base + pathname, { method: 'POST', headers, body });
  return { status: res.status, text: await res.text() };
}

async function getJson(base, pathname, { bearer } = {}) {
  const headers = {};
  if (bearer) headers.authorization = `Bearer ${bearer}`;
  const res = await fetch(base + pathname, { method: 'GET', headers });
  return { status: res.status, text: await res.text() };
}

// ---------------------------------------------------------------------------------------------
// 1. The fixture's preimage is the server's own bytes.

test('the fixture preimage is exactly what server.mjs signs and verifies', () => {
  assert.equal(typeof FIXTURE.preimage_hex, 'string');
  const server = hex(enrollTimedSignedBytes(FIXTURE.ts, FIXTURE.install_pubkey));
  assert.equal(server, FIXTURE.preimage_hex, 'a drift here means the RULED 56-byte layout moved');
  assert.equal(Buffer.from(FIXTURE.preimage_hex, 'hex').length, ORG_CONSTANTS.enrollTimedPreimageBytes);
  assert.equal(ORG_CONSTANTS.enrollTimedPreimageBytes, 56);
  assert.equal(ORG_CONSTANTS.enrollTimedDomain, 'linkup-org-enroll-v1');
  assert.equal(Buffer.from(FIXTURE.preimage_hex, 'hex').subarray(0, 20).toString('ascii'), 'linkup-org-enroll-v1');
});

test('the fixture signature is a real Ed25519 signature over those 56 bytes, with the derived key', () => {
  const { privateKey, pubkeyHex } = installKey();
  assert.equal(pubkeyHex, FIXTURE.install_pubkey, `sha256("${KEY_INFO}") must be the fixture's key`);
  assert.match(FIXTURE.sig_hex, /^[0-9a-f]{128}$/);
  const preimage = Buffer.from(FIXTURE.preimage_hex, 'hex');
  assert.ok(
    crypto.verify(null, preimage, crypto.createPublicKey(privateKey), Buffer.from(FIXTURE.sig_hex, 'hex')),
    'the fixture signature must verify against the fixture preimage',
  );
  // ...and it is not a signature over some other layout: one flipped preimage byte must fail.
  const tampered = Buffer.from(preimage);
  tampered[30] ^= 0xff;
  assert.ok(!crypto.verify(null, tampered, crypto.createPublicKey(privateKey), Buffer.from(FIXTURE.sig_hex, 'hex')));
});

// ---------------------------------------------------------------------------------------------
// 2. The server accepts the exact request the Swift client builds.

test('POST /device/v1/enroll accepts the Swift-built body and answers the frozen 201', async (t) => {
  const org = await startOrg({ now: FIXTURE.ts });
  t.after(org.close);

  // Verbatim: the same string `DeviceEnrollment.requestBody` produces (asserted on the Swift side).
  const answer = await postJson(org.base, '/device/v1/enroll', FIXTURE.request_body);

  assert.equal(answer.status, 201);
  assert.equal(answer.text, FIXTURE.enroll_201_body, 'the 201 body is the cross-platform contract too');
  const parsed = JSON.parse(answer.text);
  assert.equal(parsed.enrolled, true);
  assert.equal(parsed.install_pubkey, FIXTURE.install_pubkey);
  // §5.0 [RULED]: the bearer IS the install pubkey under the historical key name, and NO secret is minted.
  assert.equal(parsed.device_token, FIXTURE.install_pubkey);
  assert.equal(parsed.token_kind, 'install_pubkey');
  assert.equal('token' in parsed, false, 'a `token` in the 201 means the removed opaque-credential defect is back');

  // The row the device surface authenticates against now exists, once.
  assert.equal(one(org.app.db, 'SELECT COUNT(*) AS n FROM devices WHERE install_pk = ?', FIXTURE.install_pubkey).n, 1);
});

test('a fresh install can read a real announcement on the FIRST poll after enrolling', async (t) => {
  const org = await startOrg({ now: FIXTURE.ts });
  t.after(org.close);

  // The desk publishes a signed alert (§6.1) — this is the announcement the demo phone must receive.
  const created = await postJson(org.base, '/org/v1/announcements', JSON.stringify({ text: 'Gates open at 21:00' }), {
    bearer: DESK_TOKEN,
  });
  assert.equal(created.status, 201, created.text);
  const announcement = JSON.parse(created.text);
  assert.equal(announcement.kind, 'alert');
  assert.match(announcement.msg_id, /^[0-9a-f]{16}$/);

  // BEFORE enrolling, the feed answers 401 unauthorized: this is the bug the iOS task fixes, reproduced.
  const before = await getJson(org.base, '/device/v1/announcements', { bearer: FIXTURE.install_pubkey });
  assert.equal(before.status, 401);
  assert.deepEqual(JSON.parse(before.text), { error: 'unauthorized' });

  // The install enrolls itself with the bytes the Swift client builds...
  const enrolled = await postJson(org.base, '/device/v1/enroll', FIXTURE.request_body);
  assert.equal(enrolled.status, 201);

  // ...and the very next poll succeeds, serving the desk's signed frame.
  const after = await getJson(org.base, '/device/v1/announcements', { bearer: FIXTURE.install_pubkey });
  assert.equal(after.status, 200);
  const feed = JSON.parse(after.text);
  assert.equal(Number.isInteger(feed.server_time), true);
  assert.equal(feed.announcements.length, 1);
  assert.equal(feed.announcements[0].msg_id, announcement.msg_id);
  assert.equal(feed.announcements[0].frame_hex, announcement.frame_hex);
  assert.equal(feed.announcements[0].kind, 'alert');
  assert.match(feed.announcements[0].signed_frame_b64, /^[A-Za-z0-9+/]+=*$/);
});

// ---------------------------------------------------------------------------------------------
// 3. Re-enrollment is harmless: the iOS client relies on it across launches and after a 401.

test('re-enrolling the same install key is idempotent: same 201, one row, feed still 200', async (t) => {
  const org = await startOrg({ now: FIXTURE.ts });
  t.after(org.close);

  const first = await postJson(org.base, '/device/v1/enroll', FIXTURE.request_body);
  const second = await postJson(org.base, '/device/v1/enroll', FIXTURE.request_body);
  assert.equal(first.status, 201);
  assert.equal(second.status, 201);
  assert.equal(second.text, first.text);
  assert.equal(second.text, FIXTURE.enroll_201_body);
  assert.equal(one(org.app.db, 'SELECT COUNT(*) AS n FROM devices WHERE install_pk = ?', FIXTURE.install_pubkey).n, 1);
  assert.equal((await getJson(org.base, '/device/v1/announcements', { bearer: FIXTURE.install_pubkey })).status, 200);
});

// ---------------------------------------------------------------------------------------------
// 4. The refusals the iOS client classifies by name.

test('a signature over a different timestamp is refused 401 bad_signature', async (t) => {
  const org = await startOrg({ now: FIXTURE.ts });
  t.after(org.close);

  // Same key, same signature, one second of `ts` difference: the preimage changes, the signature does not.
  const skewedBody = enrollBody({
    pubkeyHex: FIXTURE.install_pubkey,
    ts: FIXTURE.ts + 1,
    sigHex: FIXTURE.sig_hex,
  });
  const answer = await postJson(org.base, '/device/v1/enroll', skewedBody);
  assert.equal(answer.status, 401);
  assert.deepEqual(JSON.parse(answer.text), { error: 'bad_signature' });

  // ...and nothing was registered by the refused attempt.
  assert.equal(one(org.app.db, 'SELECT COUNT(*) AS n FROM devices').n, 0);
  assert.equal((await getJson(org.base, '/device/v1/announcements', { bearer: FIXTURE.install_pubkey })).status, 401);
});

test('a clock more than 300 s off is refused as ts_out_of_range, before the signature is consulted', async (t) => {
  const org = await startOrg({ now: FIXTURE.ts });
  t.after(org.close);

  // Correctly signed for the SKEWED timestamp: if this came back bad_signature, a wrong clock would be
  // indistinguishable from a wrong key, which is exactly why §5.0 validates `ts` first.
  const skewedTs = FIXTURE.ts + ORG_CONSTANTS.enrollSkewSec + 1;
  const { privateKey, pubkeyHex } = installKey();
  const sigHex = crypto.sign(null, enrollTimedSignedBytes(skewedTs, pubkeyHex), privateKey).toString('hex');
  const answer = await postJson(org.base, '/device/v1/enroll', enrollBody({ pubkeyHex, ts: skewedTs, sigHex }));

  assert.equal(answer.status, 400);
  assert.deepEqual(JSON.parse(answer.text), { error: 'ts_out_of_range' });

  // One second inside the window, the same construction is accepted: the refusal above is the clock, not the body.
  const insideTs = FIXTURE.ts + ORG_CONSTANTS.enrollSkewSec;
  const insideSig = crypto.sign(null, enrollTimedSignedBytes(insideTs, pubkeyHex), privateKey).toString('hex');
  const accepted = await postJson(org.base, '/device/v1/enroll', enrollBody({ pubkeyHex, ts: insideTs, sigHex: insideSig }));
  assert.equal(accepted.status, 201, accepted.text);
});

test('a pubkey that is not 64 lowercase hex is refused 400 invalid_install_pubkey', async (t) => {
  const org = await startOrg({ now: FIXTURE.ts });
  t.after(org.close);

  const upper = await postJson(org.base, '/device/v1/enroll', enrollBody({
    pubkeyHex: FIXTURE.install_pubkey.toUpperCase(),
    ts: FIXTURE.ts,
    sigHex: FIXTURE.sig_hex,
  }));
  assert.equal(upper.status, 400);
  assert.deepEqual(JSON.parse(upper.text), { error: 'invalid_install_pubkey' });

  // Short by one character (the shape a truncated hex string has) is the same refusal.
  const short = await postJson(org.base, '/device/v1/enroll', enrollBody({
    pubkeyHex: FIXTURE.install_pubkey.slice(0, 63),
    ts: FIXTURE.ts,
    sigHex: FIXTURE.sig_hex,
  }));
  assert.equal(short.status, 400);
  assert.deepEqual(JSON.parse(short.text), { error: 'invalid_install_pubkey' });
});

// ---------------------------------------------------------------------------------------------
// 5. `--emit`: the fixture is generated from this file, never hand-typed.

if (process.argv.includes('--emit')) {
  const { privateKey, pubkeyHex } = installKey();
  const ts = FIXTURE.ts;
  const preimage = enrollTimedSignedBytes(ts, pubkeyHex);
  const sigHex = crypto.sign(null, preimage, privateKey).toString('hex');
  // `fs.writeSync` + exit: this mode must print the fixture and nothing else. Letting the registered tests run
  // would mix TAP into the output, and redirecting it into fixtures/ would corrupt the file.
  fs.writeSync(1, `${JSON.stringify({
    _note: FIXTURE._note,
    key_derivation: FIXTURE.key_derivation,
    install_pubkey: pubkeyHex,
    ts,
    preimage_hex: hex(preimage),
    preimage_len: preimage.length,
    sig_hex: sigHex,
    request_body: enrollBody({ pubkeyHex, ts, sigHex }),
    enroll_201_body: enrolledBody(pubkeyHex),
  }, null, 2)}\n`);
  process.exit(0);
}
