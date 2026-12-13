/**
 * ANNOUNCE-KEY: the debug trust anchor and the release invariant it must not break.
 *
 * Three things are proven here, all without a phone and without a Mac:
 *   1. The real desk capture is a TRUNCATED prefix of a 183-byte frame — it can never verify, and a
 *      phone holding only the demo key rejects a complete desk frame too (reason: src_id).
 *   2. A debug trust anchor that DOES know the desk key verifies the same geometry and rejects one
 *      tampered payload byte.
 *   3. No organizer key from the debug fixture ever reaches a shipping source set, and the generated
 *      debug artifacts cannot drift from the fixture that names where the key came from.
 *
 *   node --test tools/org/org_trust_anchor.test.mjs
 */

import { fileURLToPath } from 'node:url';
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { buildAlertFrame, verifyAnnouncementFrame } from '../../server/org/announce.mjs';
import { srcIdFor } from '../../core/reports/report.mjs';

const REPO = fileURLToPath(new URL('../..', import.meta.url));
const KEY_FIXTURE = path.join(REPO, 'fixtures/org/desk_key.debug.json');
const FRAME_FIXTURE = path.join(REPO, 'fixtures/org/desk_frame.debug.json');
const ANDROID_DEBUG_ASSET = path.join(REPO, 'android/app/src/debug/assets/org_keys.json');
const ANDROID_RELEASE_ASSET = path.join(REPO, 'android/app/src/main/assets/org_keys.json');
const IOS_RELEASE_ASSET = path.join(REPO, 'ios/LinkUp/Resources/org_keys.json');

const DEMO_PK = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
const DEMO_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';

const keyDoc = JSON.parse(fs.readFileSync(KEY_FIXTURE, 'utf8'));
const frameDoc = JSON.parse(fs.readFileSync(FRAME_FIXTURE, 'utf8'));
const testKey = keyDoc.test_key;
const live = frameDoc.live_capture;
const sample = frameDoc.sample_frame;

const run = (args) => {
  try {
    return { status: 0, stdout: execFileSync(process.execPath, args, { cwd: REPO, encoding: 'utf8', stdio: 'pipe' }), stderr: '' };
  } catch (err) {
    return { status: err.status ?? 1, stdout: err.stdout?.toString() ?? '', stderr: err.stderr?.toString() ?? '' };
  }
};

/** Every file a shipping build could compile or package. `src/debug` is deliberately not here. */
function shippingFiles() {
  const roots = [
    path.join(REPO, 'android/app/src/main'),
    path.join(REPO, 'android/app/src/release'),
    path.join(REPO, 'ios/LinkUp/Resources'),
  ];
  const out = [];
  const walk = (dir) => {
    if (!fs.existsSync(dir)) return;
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name === 'build' || entry.name === 'node_modules') continue;
        walk(full);
        continue;
      }
      if (['.kt', '.java', '.swift', '.json', '.xml', '.plist', '.m', '.h'].includes(path.extname(entry.name))) out.push(full);
    }
  };
  for (const root of roots) walk(root);
  return out;
}

test('the frame fixture keeps the real live capture verbatim and off by 132 bytes', () => {
  const bytes = Buffer.from(live.hex, 'hex');
  assert.equal(bytes.length, 51, 'the capture is 51 bytes, exactly as logged');
  assert.equal(bytes.length, live.bytes);
  assert.equal(bytes[0], 1, 'version 1');
  assert.equal(bytes[1], 3, 'type BCAST 0x03');
  assert.equal(bytes[3], 0, 'hop_count 0 (organizer-originated)');
  assert.equal(bytes.readUInt16BE(36), live.header.payload_len, 'payload_len field at offset 36');
  assert.equal(live.header.payload_len, 81);
  assert.equal(live.expected_total_bytes, 38 + live.header.payload_len + 64);
  assert.equal(live.expected_total_bytes, 183, '38 header + 81 payload + 64 signature');
  assert.equal(bytes.length + 132, live.expected_total_bytes, 'the paste is 132 bytes short: 68 payload + 64 sig');
  assert.equal(bytes.subarray(6, 14).toString('hex'), live.header.msg_id);
  assert.equal(bytes.readUInt32BE(14), live.header.created_at);
  assert.equal(bytes.readUInt16BE(18), live.header.ttl_sec);
  assert.equal(bytes.subarray(20, 28).toString('hex'), live.header.src_id);
  assert.equal(bytes[38], live.header.key_id, 'key_id sits at payload[0]');
  assert.equal(bytes[39], live.header.kind, 'kind ALERT 0x01 sits at payload[1]');
  assert.equal(bytes.subarray(40, 51).toString('utf8'), live.header.text_prefix);
});

test('the desk does not sign with the demo key, so a demo-key phone fails on src_id, not on Ed25519', () => {
  const demoPk = Buffer.from(DEMO_PK, 'hex');
  const demoSourceId = srcIdFor(demoPk).toString('hex');
  assert.equal(demoSourceId, '21fe31dfa154a261', 'SHA-256(RFC 8032 test key 1 pk)[0..8]');
  assert.notEqual(live.header.src_id, demoSourceId, 'the live src_id is a different key');
  assert.equal(live.signer_src_id_matches_demo_key1, false);

  // A complete frame with the live capture's exact header geometry, signed by the fixture key.
  const complete = Buffer.from(sample.hex, 'hex');
  assert.equal(complete.length, 183);
  assert.equal(complete.readUInt16BE(36), 81);
  assert.equal(Buffer.byteLength(sample.text, 'utf8'), 79, 'the QA text is 79 bytes: 2 + 79 = 81');
  assert.equal(complete.subarray(0, 20).toString('hex'), Buffer.from(live.hex, 'hex').subarray(0, 20).toString('hex'),
    'bytes 0..20 (msg_id, created_at, ttl_sec) are identical to the live capture');
  assert.equal(complete.subarray(28, 38).toString('hex'), Buffer.from(live.hex, 'hex').subarray(28, 38).toString('hex'),
    'bytes 28..38 (broadcast dst + payload_len) are identical to the live capture');

  // The live desk's own shape: key_id 1, but signed by a key that is not the demo key.
  const deskShaped = buildAlertFrame({
    signingSeedHex: testKey.seed_hex,
    keyId: 1,
    text: sample.text,
    createdAt: live.header.created_at,
    ttlSec: live.header.ttl_sec,
    msgIdHex: live.header.msg_id,
  });
  const withDemoKey = verifyAnnouncementFrame(deskShaped.frameHex, { 1: DEMO_PK });
  assert.equal(withDemoKey.ok, false);
  assert.equal(withDemoKey.reason, 'src_id',
    'a debug phone that only knows the demo key never even tries the signature: the src_id binding fails first');
  assert.notEqual(Buffer.from(deskShaped.frameHex, 'hex').subarray(20, 28).toString('hex'), live.header.src_id,
    'and the desk-shaped frame signed by any other key has a different src_id than the live desk');

  const withNoKeys = verifyAnnouncementFrame(sample.hex, {});
  assert.equal(withNoKeys.ok, false);
  assert.equal(withNoKeys.reason, 'unknown_key', 'a release build (empty store) drops it before any crypto');
});

test('the truncated live capture is rejected, never partially accepted', () => {
  for (const store of [{}, { 1: DEMO_PK }, { [testKey.key_id]: testKey.pk_hex }]) {
    const verdict = verifyAnnouncementFrame(live.hex, store);
    assert.equal(verdict.ok, false, 'a 51-byte prefix must never verify');
    assert.equal(verdict.reason, 'length');
  }
});

test('a debug anchor that knows the desk key verifies the frame and rejects one tampered byte', () => {
  const store = { [testKey.key_id]: testKey.pk_hex };
  const ok = verifyAnnouncementFrame(sample.hex, store);
  assert.equal(ok.ok, true);
  assert.equal(ok.keyId, testKey.key_id);
  assert.equal(ok.kind, 'alert');
  assert.equal(ok.text, sample.text);
  assert.equal(ok.msgId, live.header.msg_id);
  assert.equal(ok.createdAt, live.header.created_at);
  assert.equal(ok.ttlSec, live.header.ttl_sec);

  const tampered = Buffer.from(sample.hex, 'hex');
  tampered[sample.tamper.offset] ^= sample.tamper.xor;
  const bad = verifyAnnouncementFrame(tampered.toString('hex'), store);
  assert.equal(bad.ok, false);
  assert.equal(bad.reason, 'signature', 'one flipped body byte must fail Ed25519');

  // src_id is bound to the public key: a different trusted key under the same key_id also fails.
  const wrongKey = { [testKey.key_id]: DEMO_PK };
  const wrong = verifyAnnouncementFrame(sample.hex, wrongKey);
  assert.equal(wrong.ok, false);
  assert.equal(wrong.reason, 'src_id');
});

test('the release trust stores stay empty and no debug key material reaches a shipping source set', () => {
  assert.equal(fs.readFileSync(ANDROID_RELEASE_ASSET, 'utf8').trim(), '[]',
    'android/app/src/main/assets/org_keys.json must ship as an empty organizer table');
  assert.equal(fs.readFileSync(IOS_RELEASE_ASSET, 'utf8').trim(), '[]',
    'ios/LinkUp/Resources/org_keys.json must ship as an empty organizer table');

  const forbidden = new Map([
    ['demo public key', DEMO_PK],
    ['demo seed', DEMO_SEED],
    ['fixture test public key', testKey.pk_hex],
    ['fixture test seed', testKey.seed_hex],
  ]);
  const deskPk = keyDoc.desk?.pk_hex;
  if (deskPk) forbidden.set('desk public key', String(deskPk).toLowerCase());

  const leaks = [];
  for (const file of shippingFiles()) {
    const text = fs.readFileSync(file, 'utf8').toLowerCase();
    for (const [what, needle] of forbidden) {
      if (needle && text.includes(needle.toLowerCase())) leaks.push(`${path.relative(REPO, file)}: ${what}`);
    }
  }
  assert.deepEqual(leaks, [], `shipping source sets must not carry organizer key material:\n${leaks.join('\n')}`);
});

test('the debug asset bundles the demo key, the fixture names the desk key, and the test key is never bundled', () => {
  const entries = JSON.parse(fs.readFileSync(ANDROID_DEBUG_ASSET, 'utf8'));
  assert.equal(entries[0].key_id, 1, 'the RFC 8032 demo key stays at key_id 1 in every debug build');
  assert.equal(entries[0].pk, DEMO_PK);

  const desk = keyDoc.desk;
  const hasDesk = desk && desk.pk_hex;
  const byId = new Map(entries.map((e) => [e.key_id, e]));
  if (hasDesk) {
    assert.equal(byId.get(desk.key_id)?.pk, String(desk.pk_hex).toLowerCase(),
      'the debug asset must carry the desk key the fixture names');
  } else {
    assert.equal(entries.length, 1, 'with an empty desk slot the debug asset holds only the demo key');
  }
  assert.equal(entries.some((e) => e.pk === testKey.pk_hex), false,
    'the repo-known test key must never be bundled into a build');
  for (const entry of entries) {
    assert.ok(entry.key_id >= 1 && entry.key_id <= 8, 'key_id must be 1..8');
    assert.match(entry.pk, /^[0-9a-f]{64}$/, 'pk must be 64 lowercase hex');
    assert.ok(entry.label && entry.label.trim() !== '', 'label is shown in the confirmation dialog');
  }
});

test('generated debug artifacts cannot drift from the checked-in fixture', () => {
  const res = run(['tools/org/debug_trust_anchor.mjs', '--check']);
  assert.equal(res.status, 0, `generated artifacts drifted:\n${res.stdout}${res.stderr}`);
  assert.match(res.stdout, /in sync/);
  assert.ok(fs.existsSync(path.join(REPO, 'ios/LinkUp/Protocol/DeskTrustAnchor.generated.swift')),
    'the iOS debug anchor source must be checked in so Xcode needs no generator step');
});

test('the generator refuses to bundle a key_id 1 anchor or a src_id that does not match the key', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'linkup-anchor-'));
  const write = (name, mutate) => {
    const doc = JSON.parse(JSON.stringify(keyDoc));
    mutate(doc);
    const file = path.join(tmp, name);
    fs.writeFileSync(file, JSON.stringify(doc, null, 2));
    return file;
  };

  const keyId1 = write('kid1.json', (d) => {
    d.desk = { ...d.desk, key_id: 1, pk_hex: DEMO_PK, label: 'Desk', source: 'test' };
  });
  const r1 = run(['tools/org/debug_trust_anchor.mjs', '--fixture', keyId1, '--dry-run']);
  assert.equal(r1.status, 1, 'a key_id 1 anchor must be refused');
  assert.match(r1.stderr, /key_id must be 2\.\.8/);

  const badSrc = write('badsrc.json', (d) => {
    d.desk = { ...d.desk, key_id: 2, pk_hex: testKey.pk_hex, src_id_hex: '00'.repeat(8), label: 'Desk', source: 'test' };
  });
  const r2 = run(['tools/org/debug_trust_anchor.mjs', '--fixture', badSrc, '--dry-run']);
  assert.equal(r2.status, 1);
  assert.match(r2.stderr, /does not equal SHA-256\(pk\)\[0\.\.8\]/);

  const noSource = write('nosource.json', (d) => {
    d.desk = { ...d.desk, key_id: 2, pk_hex: testKey.pk_hex, src_id_hex: null, label: 'Desk', source: '' };
  });
  const r3 = run(['tools/org/debug_trust_anchor.mjs', '--fixture', noSource, '--dry-run']);
  assert.equal(r3.status, 1, 'an anchor with no provenance is refused');
  assert.match(r3.stderr, /desk\.source must say where the key came from/);

  fs.rmSync(tmp, { recursive: true, force: true });
});

test('desk_org_uri prints an import URI in the §8.2 shape the phone codecs accept', () => {
  const res = run(['tools/org/desk_org_uri.mjs', '--seed-hex', testKey.seed_hex, '--key-id', String(testKey.key_id), '--label', 'Desk (dev)', '--json']);
  assert.equal(res.status, 0, res.stderr);
  const out = JSON.parse(res.stdout);
  assert.equal(out.key_id, testKey.key_id);
  assert.equal(out.pk, testKey.pk_hex);
  assert.equal(out.src_id, testKey.src_id_hex);
  assert.equal(out.uri, `linkup://org?v=1&kid=${testKey.key_id}&pk=${testKey.pk_hex}&l=Desk%20(dev)`);
  assert.match(out.uri, /^linkup:\/\/org\?v=1&kid=[1-8]&pk=[0-9a-f]{64}&l=\S+$/,
    'kid decimal without padding, lower-hex pk, percent-encoded non-empty label');
  assert.equal(res.stdout.includes(testKey.seed_hex), false, 'the seed must never be printed');

  // key ids outside the organizer range are refused rather than silently clamped.
  const bad = run(['tools/org/desk_org_uri.mjs', '--pk-hex', testKey.pk_hex, '--key-id', '9']);
  assert.equal(bad.status, 2);
  assert.match(bad.stderr, /key id must be an integer in 1\.\.8/);
});
