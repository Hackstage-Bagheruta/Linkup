#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/netloc/traces/netloc_vectors.json,
 * the shared NET-LOC vectors for iOS, Android and the reference server (docs/spec/RADAR-3.md §NET).
 *
 *   node core/netloc/gen_netloc.mjs          # write
 *   node core/netloc/gen_netloc.mjs --check  # verify, exit 1 on drift
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { RADAR3, x25519Shared, deriveLocKey, encodePlaintext, quantizeE7 } from '../radar/radar.mjs';
import {
  NETLOC,
  deriveMailboxKey,
  epochOf,
  mailboxId,
  readerEpochs,
  sealNet,
  validateBody,
  isMailboxPath,
  openNetBody,
  netDecision,
  netStopTargets,
  applyNet,
} from './netloc.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'netloc_vectors.json');
const K = JSON.parse(fs.readFileSync(path.join(ROOT, 'fixtures', 'ble-v1.3.json'), 'utf8')).test_keys;

const A = 'a1a1a1a1a1a1a1a1';
const B = 'b2b2b2b2b2b2b2b2';
const E0 = 1797065100; // 08:45:00Z, start of epoch 1996739 (multiple of 900)

const shared = (src) => (src === A ? x25519Shared(K.x25519_a.private_hex, K.x25519_b.public_hex) : x25519Shared(K.x25519_b.private_hex, K.x25519_a.public_hex));

// ---------------------------------------------------------------------------------------------

const mailboxes = [];
for (const [src, dst] of [[A, B], [B, A]]) {
  const mk = deriveMailboxKey(shared(src), src, dst);
  for (const t of [E0 - 1, E0, E0 + 899]) {
    mailboxes.push({ src_id: src, dst_id: dst, unix: t, mailbox_key_hex: mk.toString('hex'), epoch: epochOf(t), mailbox: mailboxId(mk, epochOf(t)) });
  }
}
if (mailboxes[0].mailbox === mailboxes[3].mailbox) throw new Error('directions must differ');
if (mailboxes[0].mailbox === mailboxes[1].mailbox) throw new Error('epochs must differ');
if (mailboxes[1].mailbox !== mailboxes[2].mailbox) throw new Error('same epoch must match');

const reader_epochs = [E0 - 1, E0, E0 + 119, E0 + 120, E0 + 899].map((now) => ({ now, expected: readerEpochs(now) }));

// ---------------------------------------------------------------------------------------------

function putCase(id, src, dst, msgIdHex, createdAt, fields, nonceHex) {
  const sh = shared(src);
  const { key } = deriveLocKey(sh, src, dst);
  const mailboxKey = deriveMailboxKey(sh, src, dst);
  const put = sealNet({ key, mailboxKey, msgIdHex, createdAt, srcIdHex: src, dstIdHex: dst, plaintext: encodePlaintext(fields), nonce: Buffer.from(nonceHex, 'hex') });
  if (validateBody(put.body) || !isMailboxPath(put.path)) throw new Error(id);
  const back = openNetBody({ key, body: put.body, srcIdHex: src, dstIdHex: dst, now: createdAt + 10 });
  if (!back.ok) throw new Error(`${id}: ${back.error}`);
  return { id, src_id: src, dst_id: dst, fields, expected: { path: put.path, body: put.body } };
}

const NEAR = { latE7: quantizeE7(43.96585), lonE7: quantizeE7(28.64305), accuracyDm: 48, seq: 11, flags: RADAR3.flagReq };
const put = [
  putCase('a_radar_open_coords_req', A, B, '6a01020304050607', E0 + 30, NEAR, '606162636465666768696a6b'),
  putCase('b_answers_coords', B, A, '6b01020304050607', E0 + 41, { latE7: quantizeE7(43.9670), lonE7: quantizeE7(28.6450), accuracyDm: 80, seq: 5, flags: 0 }, '707172737475767778797a7b'),
  putCase('a_req_nofix', A, B, '6c01020304050607', E0 + 905, { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 12, flags: RADAR3.flagReq | RADAR3.flagNoFix }, '808182838485868788898a8b'),
  putCase('b_stop', B, A, '6d01020304050607', E0 + 950, { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 6, flags: RADAR3.flagStop }, '909192939495969798999a9b'),
];

// Reader-side rejections (body from put[0], read by B at now = ts + 10 unless noted).
const good = put[0].expected.body;
const keyAB = deriveLocKey(shared(A), A, B).key;
function openCase(id, body, now, srcIdHex = A, dstIdHex = B) {
  const r = openNetBody({ key: keyAB, body, srcIdHex, dstIdHex, now });
  return { id, body, now, src_id: srcIdHex, dst_id: dstIdHex, expected: r.ok ? { ok: true, value: r.value } : { ok: false, error: r.error } };
}
const flipC = (() => {
  const c = Buffer.from(good.c, 'base64url');
  c[0] ^= 1;
  return c.toString('base64url');
})();
const open = [
  openCase('ok', good, good.ts + 10),
  openCase('ok_skew_edge_old', good, good.ts + NETLOC.headerTtlSec + NETLOC.skewSec),
  openCase('stale_beyond_skew', good, good.ts + NETLOC.headerTtlSec + NETLOC.skewSec + 1),
  openCase('future_beyond_skew', good, good.ts - NETLOC.skewSec - 1),
  openCase('flipped_ciphertext', { ...good, c: flipC }, good.ts + 10),
  openCase('mid_changed_aad', { ...good, mid: '6a01020304050608' }, good.ts + 10),
  openCase('ts_changed_aad', { ...good, ts: good.ts + 1 }, good.ts + 10),
  openCase('wrong_direction_ids', good, good.ts + 10, B, A),
  openCase('extra_key', { ...good, uid: A }, good.ts + 10),
  openCase('bad_version', { ...good, v: 2 }, good.ts + 10),
  openCase('short_nonce', { ...good, n: good.n.slice(0, 12) }, good.ts + 10),
  openCase('padded_base64', { ...good, n: good.n + '=' }, good.ts + 10),
  openCase('uppercase_mid', { ...good, mid: good.mid.toUpperCase() }, good.ts + 10),
];

const paths = ['/loc/' + mailboxes[0].mailbox, '/loc/' + mailboxes[0].mailbox.toUpperCase(), '/loc/' + mailboxes[0].mailbox.slice(1), '/loc/a1a1a1a1a1a1a1a1', '/loc/' + mailboxes[0].mailbox + '/x'].map(
  (p) => ({ path: p, valid: isMailboxPath(p) }),
);

// ---------------------------------------------------------------------------------------------

const S = { now: 1000, netEnabled: true, online: true, appForeground: true, friendHasKey: true, friendInBle: false, sharingEnabled: true, radarOpen: true, netReqUntil: null, ownFix: { age: 3, accuracyM: 6 }, lastPutAt: null, lastGetAt: null };
const decision = [
  ['radar_open_put_coords_req_and_get', {}],
  ['build_switch_off', { netEnabled: false }],
  ['offline', { online: false }],
  ['background_no_net_traffic', { appForeground: false }],
  ['background_even_with_req', { appForeground: false, radarOpen: false, netReqUntil: 1030 }],
  ['legacy_friend_no_key', { friendHasKey: false }],
  ['friend_in_ble_range_uses_ble_only', { friendInBle: true }],
  ['put_rate_14s', { lastPutAt: 986, lastGetAt: 986 }],
  ['put_and_get_after_15s', { lastPutAt: 985, lastGetAt: 985 }],
  ['radar_open_sharing_off_req_only', { sharingEnabled: false }],
  ['radar_closed_answer_req', { radarOpen: false, netReqUntil: 1030, lastGetAt: 990 }],
  ['radar_closed_req_poll_60s', { radarOpen: false, lastGetAt: 940 }],
  ['radar_closed_req_poll_59s', { radarOpen: false, lastGetAt: 941 }],
  ['radar_closed_sharing_off_idle', { radarOpen: false, sharingEnabled: false }],
  ['radar_closed_answer_req_no_fix', { radarOpen: false, netReqUntil: 1030, ownFix: null, lastGetAt: 990 }],
].map(([id, o]) => {
  const input = { ...S, ...o };
  return { id, input, expected: netDecision(input) };
});

const stop = [
  {
    id: 'toggle_off_net',
    input: {
      now: 2000,
      friends: [
        { id: 'b2b2b2b2b2b2b2b2', hasKey: true, lastCoordsPutAt: 1880 },
        { id: 'c3c3c3c3c3c3c3c3', hasKey: true, lastCoordsPutAt: 1879 },
        { id: 'd4d4d4d4d4d4d4d4', hasKey: true, lastCoordsPutAt: null },
        { id: 'e5e5e5e5e5e5e5e5', hasKey: false, lastCoordsPutAt: 1990 },
      ],
    },
  },
].map((c) => ({ ...c, expected: netStopTargets(c.input) }));

function netTimeline(id, steps) {
  let st = null;
  return {
    id,
    steps: steps.map((s) => {
      if (s.rx) st = applyNet(st, s.rx, s.created_at, s.now);
      return { ...s, expected: { net_fix: st?.netFix ?? null, answer_req: st?.netReqUntil != null && s.now < st.netReqUntil } };
    }),
  };
}
const receiver = [
  netTimeline('req_window_60s_then_stop', [
    { now: 200, created_at: 195, rx: { latE7: 439670000, lonE7: 286450000, accuracyDm: 80, seq: 1, flags: RADAR3.flagReq } },
    { now: 259 },
    { now: 260 },
    { now: 261, created_at: 258, rx: { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 2, flags: RADAR3.flagStop } },
  ]),
];

// ---------------------------------------------------------------------------------------------

const doc = {
  spec: 'docs/spec/RADAR-3.md §NET (NET-LOC 7bab3c55)',
  generator: 'node core/netloc/gen_netloc.mjs',
  keys: 'x25519_a / x25519_b from fixtures/ble-v1.3.json test_keys; src/dst ids a1.. / b2..',
  constants: NETLOC,
  mailboxes,
  reader_epochs,
  put,
  open,
  paths,
  decision,
  stop,
  receiver,
};

const text = JSON.stringify(doc, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) {
    console.error('netloc_vectors.json drift: run node core/netloc/gen_netloc.mjs');
    process.exit(1);
  }
  console.log('netloc_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)}`);
}
