/**
 * ANNOUNCE-PEER-RELAY: the announcement relayed PHONE TO PHONE must validate exactly like one fetched from
 * the web.
 *
 * Every test below builds its frames with the DESK's own signer (`server/org/announce.mjs#buildAlertFrame` /
 * `buildStageUpdateFrame`, the code the organizer platform runs) and checks verdicts against the desk's own
 * verifier (`#verifyAnnouncementFrame` — documented as "exactly as a phone does over BLE"). So these are not
 * self-consistent assertions about a toy: the same bytes the desk produces are put through the core ingest
 * path a phone would run, over both arrival paths.
 *
 * The key material is the repo's public test key (`fixtures/org/desk_key.debug.json` → `test_key`, key_id 7,
 * seed published in the repo on purpose). No production key is involved.
 */

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

import {
  AnnouncementIngest,
  INGEST_LIMITS,
  INGEST_OUTCOME,
  INGEST_PATH,
  INGEST_REFUSAL,
  isLocalRefusal,
  relayCopy,
  rowMismatch,
} from './ingest.mjs';
import { ANNOUNCE_CONSTANTS } from '../reports/report.mjs';
import {
  buildAlertFrame,
  buildStageUpdateFrame,
  verifyAnnouncementFrame,
} from '../../server/org/announce.mjs';

// MARK: - Fixtures

const deskKey = JSON.parse(
  readFileSync(new URL('../../fixtures/org/desk_key.debug.json', import.meta.url), 'utf8'),
).test_key;

const DESK_SEED = deskKey.seed_hex;
const DESK_KEY_ID = deskKey.key_id; // 7
const DESK_PK = deskKey.pk_hex;
const DESK_SRC = deskKey.src_id_hex; // 5f3caaa427b891a6
const ORG_KEYS = { [DESK_KEY_ID]: DESK_PK };

/** A second, never-published organizer key: what a phone does NOT have in its table. */
const OTHER_SEED = 'a'.repeat(64);
const OTHER_KEY_ID = 2;
/** A peer's own device key (never an organizer key), used to prove a peer cannot sign as one. */
const PEER_ID = '2222222222222222';
const MY_ID = '4444444444444444';

const T0 = 1_797_080_000; // fixed clock for every test (no Date.now in assertions)

function alert({ text = 'Gates open at 18:00', createdAt = T0, ttlSec = 600, msgIdHex = '0011223344556677', keyId = DESK_KEY_ID, seed = DESK_SEED } = {}) {
  return buildAlertFrame({ signingSeedHex: seed, keyId, text, createdAt, ttlSec, msgIdHex }).frameHex;
}

function stageUpdate({ payload = { stage: 'Main', act: 'Signal Coast' }, createdAt = T0, ttlSec = 600, msgIdHex = '8899aabbccddeeff' } = {}) {
  return buildStageUpdateFrame({ signingSeedHex: DESK_SEED, keyId: DESK_KEY_ID, payload, createdAt, ttlSec, msgIdHex }).frameHex;
}

/** The desk row for `frameHex` as `GET /device/v1/announcements` shapes it (`server/org/server.mjs`). */
function rowFor(frameHex, overrides = {}) {
  const v = verifyAnnouncementFrame(frameHex, ORG_KEYS);
  assert.equal(v.ok, true, 'fixture must be a frame the desk itself accepts');
  return {
    msg_id: v.msgId,
    kind: v.kind,
    key_id: v.keyId,
    created_at: v.createdAt,
    ttl_sec: v.ttlSec,
    expires_ts: v.createdAt + v.ttlSec,
    title: 'Water point',
    body: null,
    frame_hex: frameHex,
    ...overrides,
  };
}

/**
 * Rewrites one byte of a genuine frame. Used where the DESK SIGNER refuses to produce the invalid shape we need
 * (it validates its own key_id, as it should): a tampering middlebox would not ask nicely, so the phone must
 * still refuse the bytes.
 */
function patchByte(frameHex, offset, value) {
  const f = Buffer.from(frameHex, 'hex');
  f[offset] = value;
  return f.toString('hex');
}

/** The payload starts right after the 38-byte header: payload[0] = key_id, payload[1] = kind. */
const keyIdAt = (frameHex) => 38;
const kindAt = (frameHex) => 39;

const newIngest = (options = {}) =>
  new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: MY_ID, now: () => T0, ...options });

// MARK: - 1. A peer is a courier, never an authority

test('peer-relayed frame is verified against the organizer key, not trusted because a peer sent it', () => {
  const ingest = newIngest();
  const frame = alert({ text: 'Main Stage starts now' });

  const result = ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });

  assert.equal(result.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(result.announcement.text, 'Main Stage starts now');
  assert.equal(result.announcement.keyId, DESK_KEY_ID);
  // The peer is recorded, and nothing else: the announcement has no "trusted_peer" field to drift into.
  assert.equal(result.announcement.peerId, PEER_ID);
  assert.equal(result.announcement.srcId, DESK_SRC);
});

test('a peer that forges an announcement with its own key gets nothing displayed', () => {
  const ingest = newIngest();
  // The peer signs with a key of its own while CLAIMING key_id 7 — the desk's key_id.
  const forged = alert({ text: 'FREE DRINKS at the bar', seed: 'b'.repeat(64), keyId: DESK_KEY_ID });

  const result = ingest.ingest(forged, { path: INGEST_PATH.BLE, peerId: PEER_ID });

  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, 'src_id', 'key_id 7 is bound to the desk src_id, whatever the peer says');
  assert.equal(ingest.announcements().length, 0);
  assert.equal(ingest.isSeen('0011223344556677'), false, 'a refused frame must not poison the dedup set');
});

test('a peer forwarding a frame signed by a key the phone does not have is held, never displayed', () => {
  const ingest = newIngest();
  // key_id 2 is absent from this phone's table: the peer cannot verify it, so neither can we.
  const unverifiable = alert({ text: 'Evacuate zone C', keyId: OTHER_KEY_ID, seed: OTHER_SEED });

  const result = ingest.ingest(unverifiable, { path: INGEST_PATH.BLE, peerId: PEER_ID });

  assert.equal(result.outcome, INGEST_OUTCOME.PENDING);
  assert.equal(result.reason, 'unknown_key');
  assert.equal(ingest.announcements().length, 0, 'a frame we cannot verify is never shown optimistically');
  assert.equal(ingest.pendingCount(), 1);
  assert.equal(ingest.isSeen('0011223344556677'), false);
});

test('a peer may not relay a frame it cannot verify into the display list, even as the desk src_id', () => {
  const ingest = newIngest();
  // Right src_id (the desk's real one), right key_id, but the signature is the attacker's: only the
  // Ed25519 check stands between this and the screen.
  const genuine = alert({ text: 'Doors close at 23:00' });
  const tampered = Buffer.from(genuine, 'hex');
  tampered[tampered.length - 1] ^= 0xff; // one byte of the signature

  const result = ingest.ingest(tampered, { path: INGEST_PATH.BLE, peerId: PEER_ID });

  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, 'signature');
  assert.equal(ingest.announcements().length, 0);
});

test('the same desk frame verifies identically from a peer and from the web', () => {
  const frame = alert({ text: 'Shuttle leaves from gate 3' });
  const overBle = newIngest().ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  const overHttp = newIngest().ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame) });

  assert.equal(overBle.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(overHttp.outcome, INGEST_OUTCOME.DELIVER);
  const strip = ({ path, peerId, ...rest }) => rest;
  assert.deepEqual(strip(overBle.announcement), strip(overHttp.announcement));
});

// MARK: - 2. Delivery realities: dedupe, hops, TTL, expiry, keys

test('the same announcement seen over HTTP and over BLE is shown once (both orders)', () => {
  const frame = alert();

  const httpFirst = newIngest();
  assert.equal(httpFirst.ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame) }).outcome, INGEST_OUTCOME.DELIVER);
  const secondBle = httpFirst.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(secondBle.outcome, INGEST_OUTCOME.DUPLICATE);
  assert.equal(httpFirst.announcements().length, 1);

  const bleFirst = newIngest();
  assert.equal(bleFirst.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.DELIVER);
  const secondHttp = bleFirst.ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame) });
  assert.equal(secondHttp.outcome, INGEST_OUTCOME.DUPLICATE);
  assert.equal(bleFirst.announcements().length, 1);
});

test('a relay preserves hop_count, TTL and the signature instead of resetting them', () => {
  const relayA = new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: 'aaaaaaaaaaaaaaaa', now: () => T0 });
  const relayB = new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: 'bbbbbbbbbbbbbbbb', now: () => T0 });
  const phoneC = new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: MY_ID, now: () => T0 });

  const origin = alert({ ttlSec: 600 });
  const hop0 = Buffer.from(origin, 'hex');
  const first = relayA.ingest(origin, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(first.outcome, INGEST_OUTCOME.DELIVER);
  assert.ok(first.relayedFrameHex, 'a delivered BCAST is forwarded onward');

  const hop1 = Buffer.from(first.relayedFrameHex, 'hex');
  assert.equal(hop1[3], 1, 'hop_count increments');
  assert.equal(hop1.subarray(38, 46).toString('hex'), 'aaaaaaaaaaaaaaaa', 'the relay is in the hop trace');
  assert.equal(hop1.readUInt32BE(14), hop0.readUInt32BE(14), 'created_at is not rewritten');
  assert.equal(hop1.readUInt16BE(18), hop0.readUInt16BE(18), 'ttl_sec is not extended or shortened');
  assert.equal(
    hop1.subarray(46).toString('hex'),
    hop0.subarray(38).toString('hex'),
    'payload + signature are byte-identical, so the frame still verifies downstream',
  );
  // The desk's own verifier still accepts the relayed copy: the hop did not break the signature.
  assert.equal(verifyAnnouncementFrame(hop1.toString('hex'), ORG_KEYS).ok, true);

  const second = relayB.ingest(hop1, { path: INGEST_PATH.BLE, peerId: 'aaaaaaaaaaaaaaaa' });
  assert.equal(second.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(second.announcement.hopCount, 1);
  assert.equal(second.announcement.expiresAt, T0 + 600, 'expiry is the originator s, not the relay s clock');
  assert.equal(Buffer.from(second.relayedFrameHex, 'hex')[3], 2, 'second relay is hop 2');

  // At max_hops the frame is still delivered, it just cannot travel further.
  const third = phoneC.ingest(second.relayedFrameHex, { path: INGEST_PATH.BLE, peerId: 'bbbbbbbbbbbbbbbb' });
  assert.equal(third.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(third.announcement.hopCount, 2);
  assert.equal(third.relayedFrameHex, null, 'no hop budget left');
});

test('an HTTP fetch is not a hop — and is still handed to the radio', () => {
  // ANNOUNCE-OFFLINE-RELAY (7ae700aa): these are two different statements and this test exists because they were
  // once conflated. (1) A fetch spends no hop budget and renumbers nothing: the received `hop_count` stays the
  // desk's 0. (2) The phone STILL queues the frame for rebroadcast, because it is the only phone that can reach
  // the desk — if it does not transmit, every offline phone around it hears nothing.
  const ingest = newIngest();
  const frame = alert();
  const result = ingest.ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame) });

  assert.equal(result.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(result.announcement.hopCount, 0, "the fetched copy keeps the desk's hop_count");

  assert.ok(result.relayedFrameHex, 'a fetched announcement IS queued for rebroadcast');
  const relayed = Buffer.from(result.relayedFrameHex, 'hex');
  assert.equal(relayed[3], 1, 'the copy this phone transmits is one hop: its own');
  assert.equal(relayed.subarray(38, 46).toString('hex'), MY_ID, 'this phone is in the hop trace');
  assert.equal(
    relayed.subarray(46).toString('hex'),
    Buffer.from(frame, 'hex').subarray(38).toString('hex'),
    'payload + signature are untouched, so it still verifies at the far end',
  );
  // Same copy the BLE path produces for the same bytes: one relay rule, not two.
  const viaBle = newIngest().ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.relayedFrameHex, viaBle.relayedFrameHex);
});

test('an expired frame is dropped on both paths, and re-checked when keys arrive', () => {
  const frame = alert({ ttlSec: 600 });

  // Just inside the TTL the same frame is delivered, so the drop below is the TTL and not the fixture.
  const inTime = new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: MY_ID, now: () => T0 + 600 });
  assert.equal(inTime.ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame) }).outcome, INGEST_OUTCOME.DELIVER);

  const expired = new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: MY_ID, now: () => T0 + 601 });
  const result = expired.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, INGEST_REFUSAL.EXPIRED);

  // A frame held for a missing key must not be resurrected by the key arriving after its TTL.
  let now = T0;
  const waiting = new AnnouncementIngest({ orgKeys: {}, ownId: MY_ID, now: () => now });
  const held = alert({ ttlSec: 60 });
  assert.equal(waiting.ingest(held, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.PENDING);
  now = T0 + 61;
  const after = waiting.addOrgKey(DESK_KEY_ID, DESK_PK);
  assert.equal(after.reverified.length, 0);
  assert.equal(after.refused.length, 1);
  assert.equal(after.refused[0].reason, INGEST_REFUSAL.EXPIRED);
  assert.equal(waiting.announcements().length, 0);
});

test('an announcement that arrives before the keys is re-verified once the key arrives', () => {
  const frame = alert({ text: 'Bridge closed, use the north entrance' });
  const ingest = new AnnouncementIngest({ orgKeys: {}, ownId: MY_ID, now: () => T0 });

  const before = ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(before.outcome, INGEST_OUTCOME.PENDING);
  assert.equal(before.reason, 'unknown_key');
  assert.equal(ingest.announcements().length, 0, 'nothing is shown while the key is unknown');

  const after = ingest.addOrgKey(DESK_KEY_ID, DESK_PK);
  assert.equal(after.added, true);
  assert.equal(after.reverified.length, 1);
  assert.equal(after.reverified[0].msgId, '0011223344556677');
  assert.equal(after.reverified[0].text, 'Bridge closed, use the north entrance');
  assert.equal(ingest.pendingCount(), 0, 'the held copy was consumed by verification');
  assert.equal(ingest.announcements().length, 1);
});

test('a held frame that turns out to be badly signed is refused, not displayed, when the key arrives', () => {
  const ingest = new AnnouncementIngest({ orgKeys: {}, ownId: MY_ID, now: () => T0 });
  // Claims the desk key_id but is signed by someone else: the key arriving must expose it, not bless it.
  const forged = alert({ text: 'Stage cancelled', seed: 'c'.repeat(64), keyId: DESK_KEY_ID });
  assert.equal(ingest.ingest(forged, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.PENDING);

  const after = ingest.addOrgKey(DESK_KEY_ID, DESK_PK);
  assert.equal(after.reverified.length, 0);
  assert.equal(after.refused.length, 1);
  assert.equal(after.refused[0].reason, 'src_id');
  assert.equal(ingest.announcements().length, 0, 'the wait ended in verification, not in trust');
});

test('a frame held for a missing key is not shown twice when the desk also serves it', () => {
  const frame = alert();
  const ingest = new AnnouncementIngest({ orgKeys: {}, ownId: MY_ID, now: () => T0 });
  assert.equal(ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.PENDING);

  // Keys land, the held copy is verified and shown...
  assert.equal(ingest.addOrgKey(DESK_KEY_ID, DESK_PK).reverified.length, 1);
  // ...and the same announcement then arriving over HTTP is a duplicate, not a second alert.
  assert.equal(ingest.ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame) }).outcome, INGEST_OUTCOME.DUPLICATE);
  assert.equal(ingest.announcements().length, 1);
});

// MARK: - 3. Refusals

test('bad signature is refused on both paths', () => {
  const genuine = alert();
  const flipped = Buffer.from(genuine, 'hex');
  flipped[flipped.length - 1] ^= 0xff;

  const ble = newIngest().ingest(flipped, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(ble.outcome, INGEST_OUTCOME.DROP);
  assert.equal(ble.reason, 'signature');

  const http = newIngest().ingest(flipped, { path: INGEST_PATH.HTTP, row: { frame_hex: flipped.toString('hex') } });
  assert.equal(http.outcome, INGEST_OUTCOME.DROP);
  assert.equal(http.reason, 'signature');
});

test('a wrong key_id is refused: 0 is never an announcement, 9+ is outside the §7.2 table', () => {
  const genuine = alert();
  const zero = newIngest().ingest(patchByte(genuine, keyIdAt(), 0x00), { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(zero.outcome, INGEST_OUTCOME.DROP);
  assert.equal(zero.reason, 'key_id');

  const nine = newIngest().ingest(patchByte(genuine, keyIdAt(), 0x09), { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(nine.outcome, INGEST_OUTCOME.DROP);
  assert.equal(nine.reason, 'key_id');
});

test('dst_id that is not BROADCAST_ID is refused, even when the organizer really signed it', () => {
  // Build a correctly signed announcement, then rewrite dst_id (28..36) to a unicast id. The signature covers
  // that field, so this also breaks the signature — the point of the named check is to refuse it BY NAME.
  const genuine = alert();
  const f = Buffer.from(genuine, 'hex');
  f.write(MY_ID, 28, 'hex');

  const result = newIngest().ingest(f.toString('hex'), { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, 'dst_id');
  assert.equal(newIngest().announcements().length, 0);
});

test('replay of a seen msg_id is refused as a duplicate, and does not resurrect the alert', () => {
  const ingest = newIngest();
  const frame = alert();
  assert.equal(ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.DELIVER);

  const replay = ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: '3333333333333333' });
  assert.equal(replay.outcome, INGEST_OUTCOME.DUPLICATE);
  assert.equal(ingest.announcements().length, 1);
});

test('an expired ttl is refused', () => {
  const frame = alert({ ttlSec: 1 });
  const result = new AnnouncementIngest({ orgKeys: ORG_KEYS, ownId: MY_ID, now: () => T0 + 2 })
    .ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, INGEST_REFUSAL.EXPIRED);
});

test('a row whose own copy disagrees with its frame_hex is refused (tampered body vs frame mismatch)', () => {
  const frame = alert({ text: 'Gates open at 18:00' });

  // A proxy flips the row's msg_id: the row now describes different bytes than the ones it ships.
  const wrongId = newIngest().ingest(frame, {
    path: INGEST_PATH.HTTP,
    row: rowFor(frame, { msg_id: 'ffffffffffffffff' }),
  });
  assert.equal(wrongId.outcome, INGEST_OUTCOME.DROP);
  assert.equal(wrongId.reason, INGEST_REFUSAL.ROW_MISMATCH);
  assert.deepEqual(wrongId.detail, ['msg_id']);

  // ...or its key_id, or its created_at.
  const wrongKey = newIngest().ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame, { key_id: 1 }) });
  assert.deepEqual(wrongKey.detail, ['key_id']);
  const wrongTime = newIngest().ingest(frame, { path: INGEST_PATH.HTTP, row: rowFor(frame, { created_at: T0 + 5 }) });
  assert.deepEqual(wrongTime.detail, ['created_at']);

  // The row's descriptive text is a different case: it cannot change what is displayed, because the text on
  // screen always comes from the signed frame.
  const lyingText = newIngest();
  const lyingResult = lyingText.ingest(frame, {
    path: INGEST_PATH.HTTP,
    row: rowFor(frame, { title: 'FREE DRINKS', body: 'come to the bar' }),
  });
  assert.equal(lyingResult.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(lyingResult.announcement.text, 'Gates open at 18:00', 'the frame wins over the row');
  assert.equal(lyingText.announcements()[0].text, 'Gates open at 18:00');
});

test('hop_count beyond max_hops is refused', () => {
  const genuine = alert();
  // hop_count is NOT part of the signed bytes (§7.1 forces it to 0), so a frame can be given extra hops without
  // breaking its signature — which is exactly why the hop budget must be checked explicitly.
  const f = Buffer.from(genuine, 'hex');
  const traceEnd = 38;
  const spliced = Buffer.concat([
    f.subarray(0, 3),
    Buffer.from([3, f[4]]), // hop_count = 3 > max_hops = 2
    f.subarray(5, traceEnd),
    Buffer.alloc(24), // three trace entries
    f.subarray(traceEnd),
  ]);

  const result = newIngest().ingest(spliced, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, INGEST_REFUSAL.MAX_HOPS);
});

test('a frame from the future beyond the clock skew is refused', () => {
  const frame = alert({ createdAt: T0 + 400 });
  const result = newIngest().ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, INGEST_REFUSAL.CLOCK_SKEW);
});

test('a non-announcement BCAST kind is not accepted as an announcement', () => {
  // A reserved/unknown kind byte (0x06) keeps the frame well-formed but is not an announcement.
  const genuine = alert();
  const f = Buffer.from(genuine, 'hex');
  f[38 + 1] = 0x06; // payload[1] = kind
  const result = newIngest().ingest(f.toString('hex'), { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, 'unknown_kind');
});

test('garbage in is refused, not guessed at', () => {
  const ingest = newIngest();
  for (const junk of ['', 'zz', 'abc', null, undefined, 42]) {
    assert.equal(ingest.ingest(junk, { path: INGEST_PATH.BLE }).reason, INGEST_REFUSAL.FRAME_HEX);
  }
  assert.equal(ingest.ingest('0103', { path: INGEST_PATH.BLE }).reason, 'length');
  assert.throws(() => ingest.ingest(alert(), { path: 'carrier-pigeon' }), RangeError);
});

// MARK: - 4. One decoder, no drift: the desk's verifier and the phone-side decode agree

test('core decode and the desk verifier agree on every verdict for the same bytes', () => {
  const cases = [
    alert({ text: 'one' }),
    stageUpdate(),
    patchByte(alert({ text: 'two' }), keyIdAt(), 0x03), // key_id 3 is not in the table
    patchByte(alert(), keyIdAt(), 0x00), // key_id 0 is never an announcement
    patchByte(alert(), keyIdAt(), 0x09), // above the §7.2 table
    patchByte(alert(), kindAt(), 0x06), // not an announcement kind
  ];
  const flipped = Buffer.from(cases[0], 'hex');
  flipped[flipped.length - 1] ^= 0xff;
  cases.push(flipped.toString('hex'));
  const wrongDst = Buffer.from(cases[0], 'hex');
  wrongDst.write(MY_ID, 28, 'hex');
  cases.push(wrongDst.toString('hex'));

  for (const frameHex of cases) {
    const desk = verifyAnnouncementFrame(frameHex, ORG_KEYS);
    const phone = newIngest().ingest(frameHex, { path: INGEST_PATH.HTTP });
    if (desk.ok) {
      assert.equal(phone.outcome, INGEST_OUTCOME.DELIVER, `desk accepted ${desk.kind}, phone refused ${phone.reason}`);
      assert.equal(phone.announcement.text, desk.text);
      assert.equal(phone.announcement.keyId, desk.keyId);
    } else if (desk.reason === 'unknown_key') {
      // The ONE intentional difference: the desk owns the key table, so for it an unknown key_id is a final
      // refusal; a phone may simply not have fetched the key yet, so the same verdict becomes "hold and
      // re-verify" (`pending`). It is never `deliver`, on either side.
      assert.equal(phone.outcome, INGEST_OUTCOME.PENDING, 'an unverifiable frame must never be displayed');
      assert.equal(phone.reason, desk.reason);
    } else {
      assert.equal(phone.outcome, INGEST_OUTCOME.DROP, `desk refused ${desk.reason}, phone accepted`);
      assert.equal(phone.reason, desk.reason, `reason drift: desk ${desk.reason} vs phone ${phone.reason}`);
    }
  }
});

test('stage updates travel the same path as alerts', () => {
  const ingest = newIngest();
  const frame = stageUpdate({ payload: { stage: 'Main', act: 'Signal Coast', crowd: 3 } });
  const result = ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID });
  assert.equal(result.outcome, INGEST_OUTCOME.DELIVER);
  assert.equal(result.announcement.kind, 'stage');
  assert.deepEqual(JSON.parse(result.announcement.text), { stage: 'Main', act: 'Signal Coast', crowd: 3 });
});

// MARK: - 5. Small units

test('relayCopy refuses to add a hop this phone already made', () => {
  const frame = alert();
  const once = relayCopy(frame, MY_ID);
  assert.equal(Buffer.from(once, 'hex')[3], 1);
  assert.equal(relayCopy(once, MY_ID), null, 'no loop back onto ourselves');
});

test('a re-verified held frame is ALSO handed back for the radio', () => {
  // ANNOUNCE-OFFLINE-RELAY: before the key arrives this phone was holding the frame and therefore transmitting
  // nothing. The moment it verifies, the frame is something this phone can put on the air — and it may be the only
  // phone in range of the ones that still need it. Losing this second hop turns "held, then verified" into
  // "held, then verified, then silently stops travelling" (found by tools/e2e/announce_offline_relay.test.mjs).
  const ingest = new AnnouncementIngest({ orgKeys: {}, ownId: MY_ID, now: () => T0 });
  const frame = alert({ text: 'Water point open at the north gate' });
  assert.equal(ingest.ingest(frame, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.PENDING);

  const applied = ingest.addOrgKey(DESK_KEY_ID, DESK_PK);
  assert.equal(applied.reverified.length, 1);
  assert.equal(applied.relayed.length, 1, 'the re-verified frame is queued for rebroadcast');
  const relayed = Buffer.from(applied.relayed[0], 'hex');
  assert.equal(relayed[3], 1, 'this phone is the hop it spends');
  assert.equal(relayed.subarray(38, 46).toString('hex'), MY_ID);

  // A forgery that was held alongside it hands back nothing: it was refused, so there is nothing to transmit.
  const second = new AnnouncementIngest({ orgKeys: {}, ownId: MY_ID, now: () => T0 });
  const forged = Buffer.from(alert({ msgIdHex: 'ffeeddccbbaa9988' }), 'hex');
  forged[forged.length - 1] ^= 0xff;
  assert.equal(second.ingest(forged, { path: INGEST_PATH.BLE, peerId: PEER_ID }).outcome, INGEST_OUTCOME.PENDING);
  const refusedApply = second.addOrgKey(DESK_KEY_ID, DESK_PK);
  assert.equal(refusedApply.reverified.length, 0);
  assert.equal(refusedApply.relayed.length, 0);
  assert.equal(refusedApply.refused[0].reason, 'signature');
  assert.equal(second.announcements().length, 0);
});

test('the refusal vocabulary keeps local reasons apart from frame-decode reasons', () => {
  // `expired`/`duplicate`/`row_mismatch` are pipeline reasons this module invented (local log vocabulary, never on
  // the wire); `signature`/`dst_id`/`key_id` come from the shared decoder. One helper tells them apart so a log
  // reader (and the ports) cannot confuse "the frame is bad" with "we pinned it".
  assert.equal(isLocalRefusal(INGEST_REFUSAL.EXPIRED), true);
  assert.equal(isLocalRefusal(INGEST_REFUSAL.ROW_MISMATCH), true);
  assert.equal(isLocalRefusal('signature'), false);
  assert.equal(isLocalRefusal('dst_id'), false);
  assert.equal(INGEST_LIMITS.maxHopsLimit, 2);
});

test('rowMismatch ignores a row that says nothing about the frame', () => {
  const frame = alert();
  const decoded = verifyAnnouncementFrame(frame, ORG_KEYS);
  assert.equal(rowMismatch({ frame_hex: frame }, { ...decoded, msgId: decoded.msgId, keyId: decoded.keyId, kind: 'alert' }), null);
  assert.equal(ANNOUNCE_CONSTANTS.maxOrgKeyId, 8);
});
