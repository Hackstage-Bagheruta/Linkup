/**
 * TE-2 session vectors: replay test (task 055fdf99).
 *
 *   node --test core/session/session.test.mjs
 *
 * A port is accepted only when it reproduces core/session/traces/session_vectors.json byte for
 * byte. This file therefore does two things on purpose:
 *  1. replays the COMMITTED vectors against the reference module (so a port and this module are
 *     compared to the same artifact, not to each other's current behaviour);
 *  2. measures live: builds filters, probes them with fresh non-members, and prints the observed
 *     bytes / bits-per-item / false-positive rate next to the analytic value the spec quotes.
 *     A number in the spec with no line of output behind it is a number nobody checked.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';

import {
  SESSION,
  advertPayload,
  androidScanResponse,
  buildSummary,
  bytesToHex,
  epochOf,
  inflightBudget,
  iosLocalName,
  linkArbiter,
  outboxPlan,
  parseAdvertPayload,
  parseLocalName,
  parseSummary,
  rotationDecision,
  sessionMode,
  summaryContains,
  summaryDigest,
  summaryMatchesDigest,
  summaryParams,
  tokenFor,
  tokenKey,
} from './session.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const VECTORS = JSON.parse(fs.readFileSync(path.join(HERE, 'traces/session_vectors.json'), 'utf8'));
const SPEC = fs.readFileSync(path.join(REPO, 'docs/SPEC.md'), 'utf8');

/* ------------------------------------------------------------------------------------------- */

test('the committed vectors are current (generator --check)', () => {
  const res = spawnSync(process.execPath, [path.join(HERE, 'gen_session.mjs'), '--check'], { encoding: 'utf8' });
  assert.equal(res.status, 0, `${res.stdout}${res.stderr}`);
});

test('the spec file exists and is titled as the task names it', () => {
  const doc = fs.readFileSync(path.join(REPO, 'docs/spec/v1.4-session.md'), 'utf8');
  assert.match(doc, /^# TE-2 session layer/m);
  // The version label is contested (LOW-6 also proposed v1.4), so the doc must say so out loud
  // rather than silently renumbering someone else's proposal.
  assert.match(doc, /version label/i);
});

test('no characteristic is renumbered: IDENTITY/INBOX keep 1a01/1a02, the new ones are 1a03/1a04', () => {
  const uuids = [...SPEC.matchAll(/6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a0([0-9a-f])/g)].map((m) => m[1]);
  // 0 = the service, 1 = IDENTITY, 2 = INBOX. Any 3/4/5 in SPEC.md means someone renumbered a
  // characteristic in the frozen document instead of adding one in a proposal.
  assert.deepEqual([...new Set(uuids)].sort(), ['0', '1', '2'], 'SPEC §3 must still list exactly the service + IDENTITY + INBOX');
  assert.equal(SPEC.includes('6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a03'), false, 'the new UUIDs live in the proposal, not in the frozen spec');
  assert.equal(SESSION.summaryUuid.endsWith('1a03'), true);
  assert.equal(SESSION.outboxUuid.endsWith('1a04'), true);
  assert.notEqual(SESSION.summaryUuid, SESSION.serviceUuid);
  assert.notEqual(SESSION.outboxUuid, SESSION.summaryUuid);
});

/* ------------------------------------------------------------------------------------------------
 * §1 rotating token
 * ---------------------------------------------------------------------------------------------- */

test('token: K_tok and the epoch tokens reproduce the committed bytes', () => {
  const { token_key_ikm_hex, token_key_hex } = VECTORS.advert.token_derivation;
  const key = tokenKey(Buffer.from(token_key_ikm_hex, 'hex'));
  assert.equal(bytesToHex(key), token_key_hex);
  for (const row of VECTORS.advert.rotation_sequence) {
    assert.equal(bytesToHex(tokenFor(key, row.epoch)), row.token_hex, `epoch ${row.epoch}`);
    assert.equal(epochOf(row.unix_time), row.epoch, `epochOf(${row.unix_time})`);
    assert.equal(bytesToHex(advertPayload({ token: tokenFor(key, row.epoch), epoch: row.epoch, digest: 0xbeef, flags: 3 })), row.advert_payload_hex);
  }
});

test('token: rotation is recognised as rotation, never re-read as a new peer', () => {
  const rows = VECTORS.advert.rotation_sequence;
  assert.deepEqual(rows.map((r) => r.expected.decision), ['new_peer', 'rotated', 'rotated', 'rotated', 'rotated']);
  assert.deepEqual(rows.slice(1).map((r) => r.expected.read_identity), [false, false, false, false]);
  // The whole point of rec. 3: only the very first sighting costs an IDENTITY read.
  const identityReads = rows.filter((r) => r.expected.read_identity).length;
  assert.equal(identityReads, 1);
  console.log(`# token rotation: ${rows.length} ads across epochs ${rows[0].epoch}..${rows.at(-1).epoch}, IDENTITY reads = ${identityReads}`);
});

test('token: cached-peer and friend cases replay', () => {
  for (const c of VECTORS.advert.rotation_cases) {
    const observed = parseAdvertPayload(Buffer.from(c.observed_hex, 'hex'));
    const cached = c.cached ? { token: Buffer.from(c.cached.token_hex, 'hex'), epochLo: c.cached.epoch_lo } : null;
    const expect = c.expect_token_hex ? Buffer.from(c.expect_token_hex, 'hex') : null;
    const got = rotationDecision({ cached, observed, expect });
    assert.equal(got.decision, c.expected.decision, c.id);
    assert.equal(got.readIdentity, c.expected.read_identity, c.id);
    assert.equal(got.rebind, c.expected.rebind, c.id);
  }
});

test('token: an unreadable payload never guesses (falls back to v1.3 behaviour)', () => {
  const short = parseAdvertPayload(Buffer.from(VECTORS.advert.payload_hex, 'hex').subarray(0, 12));
  assert.equal(short.ok, false);
  assert.equal(rotationDecision({ cached: null, observed: short }).decision, 'unreadable');
  assert.equal(rotationDecision({ cached: null, observed: short }).readIdentity, false);
});

test('advert: the Android scan response is exactly the 31-byte budget, primary ad untouched', () => {
  const payload = Buffer.from(VECTORS.advert.payload_hex, 'hex');
  const sr = androidScanResponse(payload);
  assert.equal(sr.bytes.length, 31);
  assert.equal(sr.bytes[0], 31, 'AD length byte covers the whole structure');
  assert.equal(sr.bytes[1], 0x21, 'AD type = service data, 128-bit UUID');
  assert.equal(bytesToHex(sr.bytes), VECTORS.advert.android_scan_response.service_data_hex);
  assert.equal(sr.bytes.length + 21, 52, 'primary ad (21 B) + scan response (31 B)');
  console.log(`# android scan response: ${sr.bytes.length} B = 1 len + 1 type + 16 uuid + 13 data (primary ad unchanged at 21 B)`);
});

test('advert: iOS local name round-trips in both forms and is a hint, not a field', () => {
  const payload = Buffer.from(VECTORS.advert.payload_hex, 'hex');
  const full = iosLocalName(payload, 'full');
  const short = iosLocalName(payload, 'short');
  assert.equal(full, VECTORS.advert.ios_local_name.full);
  assert.equal(short, VECTORS.advert.ios_local_name.short);
  assert.equal(full.length, 19);
  assert.equal(short.length, 11);
  const pf = parseLocalName(full);
  assert.deepEqual(
    { ok: pf.ok, form: pf.form, token: bytesToHex(pf.token), epochLo: pf.epochLo, digest: pf.digest },
    { ok: true, form: 'full', token: VECTORS.advert.payload_parse.token_hex, epochLo: VECTORS.advert.payload_parse.epoch_lo, digest: VECTORS.advert.payload_parse.digest },
  );
  const ps = parseLocalName(short);
  assert.equal(ps.ok, true);
  assert.equal(ps.form, 'short');
  assert.equal(ps.token.length, 4);
  assert.equal(ps.digest, null);
  assert.equal(parseLocalName('not-a-linkup-name').reason, 'prefix');
  assert.equal(parseLocalName('lu1ABC').reason, 'length');
  const bad = 'lu1' + full.slice(3, 5) + '0' + full.slice(6);
  assert.equal(parseLocalName(bad).ok, true, 'wrong payload still parses; the token simply will not match');
});

test('token: 48 bits is enough at festival density, and the label says why', () => {
  // 552 = the phones in radio range at the densest venue in the TE-0 simulator (k = 200 neighbours,
  // rounded up to a plausible 20 m crowd), all rotating in the same 900 s epoch.
  const peers = 552;
  const collision = (peers * (peers - 1)) / 2 / 2 ** 48;
  assert.ok(collision < 1e-6, `collision probability ${collision} must be negligible`);
  console.log(`# token space 2^48: ${peers} peers in one epoch give a collision probability of ${collision.toExponential(2)}`);
});

test('token: recognising a rotation is O(peers) HMACs, measured', () => {
  const key = tokenKey(Buffer.from(VECTORS.advert.token_derivation.token_key_ikm_hex, 'hex'));
  const peers = 552;
  const epoch = VECTORS.advert.rotation_sequence[0].epoch;
  const started = process.hrtime.bigint();
  for (let i = 0; i < peers; i += 1) tokenFor(key, epoch + i);
  const ms = Number(process.hrtime.bigint() - started) / 1e6;
  assert.ok(ms < 100, `candidate scan must be cheap, took ${ms} ms`);
  console.log(`# ${peers} candidate tokens in ${ms.toFixed(2)} ms (${(ms / peers * 1000).toFixed(1)} us each)`);
});

/* ------------------------------------------------------------------------------------------------
 * §2 SUMMARY
 * ---------------------------------------------------------------------------------------------- */

test('summary: the size and false-positive arithmetic in the spec is what the code does', () => {
  console.log('# n   enc    bytes  bits/item  analytic-eps  measured-fp  members  reads@185');
  for (const row of [...VECTORS.summary.gcs_table, ...VECTORS.summary.bloom_table]) {
    console.log(`# ${String(row.n).padEnd(3)} ${row.enc.padEnd(6)} ${String(row.value_bytes).padStart(5)}  ${String(row.bits_per_item).padStart(9)}  ${String(row.analytic_eps).padStart(12)}  ${String(row.measured_fp_rate).padStart(11)}  ${row.members_found}/${row.n}   ${row.reads_at_mtu_185}`);
    assert.equal(row.members_found, row.n, `${row.enc} n=${row.n} must find every member`);
    assert.equal(row.decode_errors, 0, `${row.enc} n=${row.n} decode errors`);
    assert.ok(row.value_bytes <= SESSION.summaryMaxValueBytes, 'value fits one ATT attribute');
    // Measured false positives must stay within a factor of 2 of the analytic prediction. A tighter
    // bound would be flaky at 20 000 probes; a looser one would hide a broken mapping.
    if (row.analytic_eps >= 0.001) {
      assert.ok(row.measured_fp_rate <= row.analytic_eps * 2, `${row.enc} n=${row.n}: measured ${row.measured_fp_rate} vs analytic ${row.analytic_eps}`);
    }
  }
  const gcs255 = VECTORS.summary.gcs_table.find((r) => r.n === 255);
  const bloom255 = VECTORS.summary.bloom_table.find((r) => r.n === 255);
  assert.ok(gcs255.measured_fp_rate < bloom255.measured_fp_rate, 'GCS beats Bloom on false positives at the cap');
  assert.ok(gcs255.value_bytes < 400, 'and still fits 2 reads at MTU 185');
});

test('summary: GCS layout replays byte for byte', () => {
  const layout = VECTORS.summary.gcs_layout;
  const value = buildSummary(layout.ids, { enc: 1 });
  assert.equal(bytesToHex(value), layout.value_hex);
  assert.equal(value[0], layout.header.ver_enc);
  assert.equal(value[1], layout.header.n);
  assert.equal(value[2], layout.header.param_a_F);
  assert.equal(value[3], layout.header.param_b_P);
  assert.equal(value.readUInt16BE(4), layout.header.payload_len);
  assert.equal(value.readUInt16BE(6), layout.header.digest);
  assert.equal(summaryDigest(value), layout.digest_recomputed);
  assert.equal(summaryMatchesDigest(value), true);
  const parsed = parseSummary(value);
  assert.equal(parsed.totalBytes, layout.total_bytes);
  console.log(`# gcs layout: ${layout.total_bytes} B, F=${layout.header.param_a_F} P=${layout.header.param_b_P} n=${layout.header.n} digest=${layout.header.digest}`);
});

test('summary: membership answers are the committed ones (including the false positives)', () => {
  const value = buildSummary(VECTORS.summary.gcs_layout.ids, { enc: 1 });
  for (const row of VECTORS.summary.membership) {
    assert.equal(summaryContains(value, row.id_hex), row.expected, row.label);
  }
  const bloom = buildSummary(VECTORS.summary.bloom_layout.ids, { enc: 2 });
  assert.equal(bytesToHex(bloom), VECTORS.summary.bloom_layout.value_hex);
  for (const row of VECTORS.summary.bloom_layout.membership) {
    assert.equal(summaryContains(bloom, row.id_hex), row.expected, `bloom ${row.id_hex}`);
  }
});

test('summary: an empty filter is 8 bytes and matches nothing', () => {
  const empty = buildSummary([], { enc: 1 });
  assert.equal(bytesToHex(empty), VECTORS.summary.empty.value_hex);
  assert.equal(parseSummary(empty).n, 0);
  assert.equal(parseSummary(empty).payloadLen, 0);
  assert.equal(summaryContains(empty, VECTORS.summary.empty.value_hex.slice(0, 16)), VECTORS.summary.empty.contains);
});

test('summary: every committed parse error is still an error, with the same reason', () => {
  for (const row of VECTORS.summary.parse_errors) {
    const bytes = Buffer.from(row.hex, 'hex');
    if (row.expected) {
      assert.equal(parseSummary(bytes).reason, row.expected, row.id);
    }
    if (row.id === 'torn_digest') {
      assert.equal(parseSummary(bytes).ok, row.expected_parse, 'a torn read still parses');
      assert.equal(summaryMatchesDigest(bytes), row.expected_digest_matches, 'but the digest catches it');
    }
  }
});

test('summary: parameters are monotone and bounded over the whole item budget', () => {
  let previousBytes = 0;
  for (let n = 1; n <= SESSION.summaryMaxItems; n += 1) {
    const { F, P } = summaryParams(n);
    assert.ok(F >= 8 && F <= 32, `F(${n}) = ${F}`);
    assert.ok(P >= 1 && P <= 24, `P(${n}) = ${P}`);
    const value = buildSummary(Array.from({ length: n }, (_, i) => crypto.createHash('sha256').update(`sweep-${i}`).digest('hex').slice(0, 16)));
    assert.ok(value.length >= previousBytes, `bytes must not shrink with n at n=${n}`);
    assert.ok(value.length <= SESSION.summaryMaxValueBytes, `n=${n} must fit one attribute`);
    previousBytes = value.length;
  }
  console.log(`# parameter sweep 1..${SESSION.summaryMaxItems}: max value ${previousBytes} B, all inside ${SESSION.summaryMaxValueBytes} B, non-decreasing`);
});

test('summary: read procedure arithmetic (chunk = mtu - 1) is what the vectors claim', () => {
  for (const row of [...VECTORS.summary.gcs_table, ...VECTORS.summary.bloom_table]) {
    assert.equal(row.reads_at_mtu_185, Math.max(1, Math.ceil(row.value_bytes / 184)), `mtu 185, n=${row.n}`);
    assert.equal(row.reads_at_mtu_23, Math.max(1, Math.ceil(row.value_bytes / 22)), `mtu 23, n=${row.n}`);
  }
});

/* ------------------------------------------------------------------------------------------------
 * §3 OUTBOX
 * ---------------------------------------------------------------------------------------------- */

test('outbox: plan replays for every committed case, including backpressure', () => {
  const fixture = VECTORS.outbox;
  for (const row of fixture.cases) {
    const summary = row.peer_summary_hex === null ? null : Buffer.from(row.peer_summary_hex, 'hex');
    const plan = outboxPlan({ frames: fixture.frames, peerUserId: fixture.peer_user_id, peerSummary: summary, credit: row.credit });
    assert.equal(plan.mode, row.expected.mode, row.id);
    assert.equal(plan.summaryUsed, row.expected.summary_used, row.id);
    assert.deepEqual(plan.send, row.expected.send, `${row.id} send`);
    assert.deepEqual(plan.held, row.expected.held, `${row.id} held`);
    assert.equal(plan.creditUsed, row.expected.credit_used, `${row.id} credit_used`);
    assert.equal(plan.creditLeft, row.expected.credit_left, `${row.id} credit_left`);
  }
  const byId = Object.fromEntries(fixture.cases.map((c) => [c.id, c]));
  assert.equal(byId.zero_credit_sends_nothing.expected.send.length, 0);
  assert.equal(byId.with_summary_credit_2_backpressure.expected.send.length, 2);
  assert.equal(byId.torn_summary_falls_back_to_push_all.expected.summary_used, false, 'a torn summary must degrade to push-all, not to silence');
  console.log(`# outbox: ${fixture.cases.length} plans replayed; ${byId.with_summary_credit_8.expected.held.length} frames held with a summary, ${byId.no_summary_push_all.expected.send.length} sent without one`);
});

test('outbox: a dst frame is never withheld, whatever the summary says', () => {
  const fixture = VECTORS.outbox;
  const direct = fixture.frames.find((f) => f.dstId === fixture.peer_user_id && f.origin === 'own');
  const plan = outboxPlan({ frames: fixture.frames, peerUserId: fixture.peer_user_id, peerSummary: null, credit: 1 });
  assert.equal(plan.send[0], direct.msgId, 'dst-first ordering even at credit 1');
  const held = plan.held.find((h) => h.msgId === direct.msgId);
  assert.equal(held, undefined, 'the dst frame is not in the held list');
});

test('outbox: inflight budget follows the ACTUAL mtu, including the 23-byte floor', () => {
  for (const row of VECTORS.outbox.inflight) {
    const budget = inflightBudget(row.mtu);
    assert.equal(budget.chunkBytes, row.chunkBytes);
    assert.equal(budget.bytes, row.bytes);
    assert.ok(budget.bytes >= 4 * 20);
  }
  assert.equal(inflightBudget(23).chunkBytes, 20);
  assert.equal(inflightBudget(517).chunkBytes, 512);
});

test('outbox: simultaneous connects collapse deterministically on user_id', () => {
  for (const row of VECTORS.outbox.arbiter) {
    assert.equal(linkArbiter(row.local, row.peer), row.expected);
    assert.equal(linkArbiter(row.peer, row.local), row.expected === 'keep_central' ? 'abandon' : 'keep_central');
  }
  assert.equal(linkArbiter('0000000000000000', '0000000000000000'), 'abandon', 'equal ids: no claim, do not double-connect');
});

/* ------------------------------------------------------------------------------------------------
 * §4 old-peer fallback
 * ---------------------------------------------------------------------------------------------- */

test('fallback: mode is decided by service discovery alone, and a half-v1.4 peer is v1.3', () => {
  for (const row of VECTORS.fallback.cases) {
    assert.equal(sessionMode(row.characteristics), row.expected.mode, row.id);
  }
  assert.equal(VECTORS.fallback.v13_wire_bytes_changed, 0);
  const v13 = VECTORS.fallback.cases.find((c) => c.id === 'v13_peer_no_new_chars');
  assert.equal(v13.expected.new_bytes, 0);
  assert.equal(v13.expected.notify, 'none');
});

test('fallback: the UUID compare is case-insensitive on both platforms', () => {
  assert.equal(sessionMode([SESSION.summaryUuid.toUpperCase(), SESSION.outboxUuid.toUpperCase()]), 'v14');
  assert.equal(sessionMode([]), 'v13');
  assert.equal(sessionMode(null), 'v13');
});

/* ------------------------------------------------------------------------------------------------
 * §5 spike sheet: the one file that must NOT contain numbers yet
 * ---------------------------------------------------------------------------------------------- */

test('spike sheet is consistent: NOT_RUN means no values, MEASURED means all of them', () => {
  const sheet = JSON.parse(fs.readFileSync(path.join(REPO, 'fixtures/te2-session-spike.json'), 'utf8'));
  assert.ok(sheet.status_values.includes(sheet.status), `unknown status ${sheet.status}`);
  assert.ok(sheet.rows.length >= 10, 'every §5.2 row must be present');
  for (const row of sheet.rows) {
    assert.ok(row.id && row.setup && row.trigger, `row ${row.id} must describe what to do`);
    assert.ok(Array.isArray(row.metrics) && row.metrics.length > 0, `row ${row.id} must name its metrics`);
    if (sheet.status === 'NOT_RUN') {
      assert.equal(row.value, null, `row ${row.id} has a value while the sheet says NOT_RUN — that is a fabricated measurement`);
      assert.deepEqual(row.trials, [], `row ${row.id} has trials while the sheet says NOT_RUN`);
    }
    if (sheet.status === 'MEASURED') {
      assert.notEqual(row.value, null, `row ${row.id} is empty while the sheet says MEASURED`);
    }
  }
  // The question §5 exists to answer, and the guarantee §4 makes, must both be on the sheet.
  assert.ok(sheet.rows.some((r) => r.id === 'IOS-BG-PULL'));
  assert.ok(sheet.rows.some((r) => r.id === 'LEGACY-MIXED'));
  assert.match(sheet.question, /backgrounded iPhone/);
  console.log(`# spike sheet: status=${sheet.status}, ${sheet.rows.length} rows, all values null (not measured here)`);
});

test('the spec quotes only numbers the vectors actually contain', () => {
  const doc = fs.readFileSync(path.join(REPO, 'docs/spec/v1.4-session.md'), 'utf8');
  const nums = VECTORS.spec_numbers;
  // Bytes and read counts appear in prose; if a parameter change moves them, the prose must move too.
  assert.ok(doc.includes(`${nums.summary_value_bytes_n255} bytes`), 'the 255-item value size must match the vectors');
  assert.ok(doc.includes(`${nums.summary_reads_mtu185_n255} ATT reads at MTU 185`), 'the read count must match the vectors');
  assert.ok(doc.includes('2.1e-3'), 'the measured false-positive rate must match the vectors');
  assert.ok(doc.includes(String(VECTORS.constants.token_epoch_sec)), 'the rotation period must match the constants');
  assert.ok(doc.includes('552'), 'the density figure used for the collision bound must be stated');
});
