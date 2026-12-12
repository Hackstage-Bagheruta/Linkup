import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CATEGORIES,
  REPORT_CONSTANTS,
  ReportStore,
  canSendReport,
  decodeFrame,
  shouldPrompt,
} from './report.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'report_vectors.json'), 'utf8'));
const orgKeys = { 1: vectors.keys.org_key_id_1_pk };

test('human-lead thresholds and 10 categories', () => {
  assert.equal(CATEGORIES.length, 10);
  assert.deepEqual(CATEGORIES.map((c) => c.code), [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
  const t = Object.fromEntries(CATEGORIES.map((c) => [c.id, c.threshold]));
  for (const id of ['medical', 'fire_smoke', 'lost_person', 'fight']) assert.equal(t[id], 3, id);
  for (const id of ['overcrowding', 'blocked_exit']) assert.equal(t[id], 10, id);
  const rest = CATEGORIES.filter((c) => ![3, 10].includes(c.threshold));
  assert.equal(rest.length, 4);
  assert.equal(CATEGORIES[9].id, 'long_queue');
  for (const c of rest) assert.equal(c.threshold, 25, c.id);
  for (const c of CATEGORIES) assert.ok(c.ttlSec >= 1 && c.ttlSec <= 21600, `${c.id} ttl within SPEC §5.1`);
});

test('frames decode, fit BLE limits at hop 2, signature survives relay', () => {
  for (const v of vectors.frames) {
    const d = decodeFrame(v.frame, orgKeys);
    assert.deepEqual(d, v.expected, v.id);
    assert.ok(v.bytes <= 512, `${v.id} <= 512 B`);
    const payloadLen = Buffer.from(v.frame, 'hex').readUInt16BE(36);
    assert.ok(payloadLen >= 3 && payloadLen <= 394, `${v.id} BCAST payload_len 3..394`);
  }
  assert.equal(vectors.frames.find((f) => f.id === 'report_relayed_hop2').bytes, 38 + 16 + 44 + 64);
});

test('decode errors', () => {
  for (const v of vectors.decode_errors) {
    assert.deepEqual(decodeFrame(v.frame, orgKeys), v.expected, v.id);
  }
});

test('store scenarios (threshold, voting, expiry, resolve, rate limit, dedup)', () => {
  for (const s of vectors.scenarios) {
    const store = new ReportStore();
    for (const [i, step] of s.steps.entries()) {
      const result = store.apply(decodeFrame(step.frame, orgKeys));
      assert.deepEqual({ result, state: store.state(s.report_id, step.now) }, step.expected, `${s.id} step ${i}`);
    }
  }
});

test('prompt rule and sender rate limit', () => {
  for (const p of vectors.prompt) assert.equal(shouldPrompt(p.input), p.expected, p.id);
  for (const r of vectors.rate_limit) assert.equal(canSendReport(r.own_report_times, r.now), r.expected, r.id);
});

test('server contract example is consistent with the BLE frames', () => {
  const store = new ReportStore();
  for (const f of vectors.server.get_active_response.frames) store.apply(decodeFrame(f, orgKeys));
  const r = vectors.server.get_active_response.reports[0];
  const st = store.state(r.report_id, vectors.server.get_active_response.server_time);
  assert.deepEqual({ yes: r.yes, no: r.no, status: r.status }, st);
  assert.equal(r.expires_at - r.created_at, CATEGORIES[r.category].ttlSec);
  assert.equal(REPORT_CONSTANTS.selfSignedKeyId, 0);
});
