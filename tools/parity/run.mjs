#!/usr/bin/env node
/**
 * BUGHUNT-3 (fb8749a3) — cross-platform wire/crypto/codec parity driver.
 *
 * The same bytes go through three implementations: core (imported for real, or the fixtures generator's
 * expected verdict for the v1 wire corpus), plus the iOS and Android transcriptions in tools/parity/ports/
 * (each branch cites the Swift/Kotlin line it came from). Verdicts are diffed; a mismatch is a finding.
 *
 *   node tools/parity/run.mjs            table + summary, exit 1 on any divergence
 *   node tools/parity/run.mjs --json     machine-readable findings (for the audit doc)
 *   node tools/parity/run.mjs --verbose  also print every agreeing vector
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  androidDecode,
  androidPipeline,
  iosDecode,
  iosPipeline,
  setOwnId,
} from './ports/frames.mjs';
import {
  androidReportVerify,
  androidVectorDecode,
  iosReportVerify,
  iosReportVerifyFrame,
  referenceReportVerify,
} from './ports/report.mjs';
import { Sketch, iosRho64, coreRho64, hash64, normalizeBleAddress } from './ports/hll.mjs';
import { referenceSasFromFixture } from './ports/sas.mjs';
import * as meetReference from '../../core/meet/meet_link.mjs';
import * as coreReport from '../../core/reports/report.mjs';
import * as coreHeat from '../../core/heatmap/heatmap.mjs';
import * as meetPorts from './ports/meet.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const read = (p) => JSON.parse(fs.readFileSync(path.join(REPO, p), 'utf8'));
const fromHex = (s) => Buffer.from(s, 'hex');
const hex = (b) => Buffer.from(b).toString('hex');

const ARGS = new Set(process.argv.slice(2));
const results = [];

/** organizer key table used by the transcribed iOS report path (key_id -> pk hex). */
let ORG_KEYS = {};

/** Normalise a verdict string ("deliver" / "drop:ttl") or a {decision, reason} object. */
function norm(v) {
  if (typeof v === 'string') {
    return v.startsWith('drop')
      ? { decision: 'drop', reason: v.slice(5), text: v }
      : { decision: 'accept', reason: null, text: v };
  }
  return { decision: v.decision, reason: v.reason ?? null, text: v.reason ? `${v.decision}:${v.reason}` : v.decision, where: v.where };
}

/**
 * A vector agrees when all three take the same decision (accept/drop) AND the two ports name the same reason.
 * `core` keeps its own reason vocabulary (core/… reason strings are the vector reason names, not DropReason),
 * so its reason is reported but not compared.
 */
function record(suite, vector, coreV, iosV, androidV, citations, mode = 'verdict') {
  const core = norm(coreV);
  const ios = norm(iosV);
  const android = norm(androidV);
  let agree;
  if (mode === 'value') {
    // The vector IS a value (registers, estimate, SAS code, formatted text): all three must be identical.
    agree = core.text === ios.text && ios.text === android.text;
  } else {
    // Decisions must match three ways; the two ports must name the same reason. core keeps its own vocabulary.
    agree = core.decision === ios.decision && ios.decision === android.decision && ios.reason === android.reason;
  }
  results.push({ suite, vector, core, ios, android, agree, citations, mode });
}

// MARK: - crypto helpers (the reference primitives both ports run)

function ed25519Verify(pk32, msg, sig64) {
  try {
    const spki = Buffer.concat([fromHex('302a300506032b6570032100'), pk32]);
    const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
    return crypto.verify(null, msg, key, sig64);
  } catch {
    return false;
  }
}
const srcIdFor = (pk32) => crypto.createHash('sha256').update(pk32).digest().subarray(0, 8);

const u16be = (n) => {
  const b = Buffer.alloc(2);
  b.writeUInt16BE(n & 0xffff, 0);
  return b;
};
const u32be = (n) => {
  const b = Buffer.alloc(4);
  b.writeUInt32BE(n >>> 0, 0);
  return b;
};

/** SPEC §7.1 signed preimage of a transcribed frame: 38-byte header with hop_count zeroed + payload. */
function signedBytesOf(frame) {
  return Buffer.concat([
    Buffer.from([1, frame.type, frame.rawFlags, 0, frame.maxHops, 0]),
    frame.msgId,
    u32be(frame.createdAt),
    u16be(frame.ttlSec),
    frame.srcId,
    frame.dstId,
    u16be(frame.payload.length),
    frame.payload,
  ]);
}

// MARK: - suite: SPEC v1 wire corpus (fixtures/ble-v1.json)

const BC_REPORT = 3;
const BC_VOTE = 4;
const TYPE_BCAST = 3;
const TYPE_FRIEND_REQ = 5;

/** §7.1/§7.2 + LOW-6 verifier, dispatched the way each port does it (see the citations). */
function makeVerify(orgPk, port) {
  return (frame) => {
    if (frame.type === TYPE_FRIEND_REQ) {
      const senderIk = frame.payload.subarray(0, 32);
      return ed25519Verify(senderIk, signedBytesOf(frame), frame.signature)
        ? { ok: true }
        : { ok: false, reason: 'bad_signature' };
    }
    if (frame.type !== TYPE_BCAST) return { ok: true };
    const keyId = frame.payload[0];
    const kind = frame.payload[1];
    if (kind === BC_REPORT || kind === BC_VOTE) {
      // iOS reports through IssueReportCodec (RelayEngine.swift:369-380); Android validates the payload in
      // FrameCodec.kt:334-369 first and then verifies in OrgKeyStore.kt:113-127.
      if (port === 'ios') {
        const r = iosReportVerifyFrame(frame, ORG_KEYS);
        return r.decision === 'accept' ? { ok: true } : { ok: false, reason: r.reason };
      }
      if (keyId !== 0 || frame.payload.length < 44) return { ok: false, reason: 'unknown_key' };
      const pk = frame.payload.subarray(12, 44);
      if (!srcIdFor(pk).equals(frame.srcId)) return { ok: false, reason: 'organizer_source' };
      return ed25519Verify(pk, signedBytesOf(frame), frame.signature)
        ? { ok: true }
        : { ok: false, reason: 'bad_signature' };
    }
    if (keyId === 0 || keyId !== 1) return { ok: false, reason: 'unknown_key' };
    if (!srcIdFor(orgPk).equals(frame.srcId)) return { ok: false, reason: 'organizer_source' };
    return ed25519Verify(orgPk, signedBytesOf(frame), frame.signature)
      ? { ok: true }
      : { ok: false, reason: 'bad_signature' };
  };
}

function suiteWire() {
  const doc = read('fixtures/ble-v1.json');
  const orgPk = fromHex(doc.organizer_test_key.public_key_hex);
  ORG_KEYS = { 1: doc.organizer_test_key.public_key_hex };

  for (const v of doc.frames) {
    setOwnId(v.receiver_id);
    const raw = fromHex(v.hex);
    record(
      'wire/v1',
      v.id,
      v.expected, // fixtures/test_vectors.py is the generator of this corpus: its assertion IS the reference
      iosPipeline(raw, v.now_unix_sec, {
        seen: new Set(v.seen_message_ids || []),
        verify: makeVerify(orgPk, 'ios'),
      }).verdict,
      androidPipeline(raw, v.now_unix_sec, {
        seen: new Set(v.seen_message_ids || []),
        verify: makeVerify(orgPk, 'android'),
      }).verdict,
      'ports/frames.mjs; expected from fixtures/ble-v1.json',
    );
  }

  for (const seq of doc.sequences || []) {
    const run = (pipeline, port) => {
      const seen = new Set();
      const verify = makeVerify(orgPk, port);
      return seq.frames
        .map((id) => {
          const v = doc.frames.find((f) => f.id === id);
          setOwnId(v.receiver_id);
          return pipeline(fromHex(v.hex), v.now_unix_sec, { seen, verify }).verdict;
        })
        .join(' -> ');
    };
    record(
      'wire/v1-sequence',
      seq.id,
      'drop:bad_signature -> deliver_and_relay',
      run(iosPipeline, 'ios'),
      run(androidPipeline, 'android'),
      'fixtures/ble-v1.json sequences (forged drop must not poison dedup)',
    );
  }
}

// MARK: - suite: LOW-6 REPORT / VOTE / RESOLVE (core/reports/traces/report_vectors.json)

function suiteReports() {
  const doc = read('core/reports/traces/report_vectors.json');
  const ctx = { orgKeys: { 1: doc.keys.org_key_id_1_pk } };
  ORG_KEYS = ctx.orgKeys;

  for (const v of doc.decode_errors ?? []) {
    const expected = v.expected?.ok === false ? { decision: 'drop', reason: v.expected.reason } : { decision: 'accept', reason: null };
    record(
      'report/negative',
      v.id,
      expected,
      iosReportVerify(v.frame, ctx),
      androidReportVerify(v.frame, ctx),
      'core/reports/report.mjs:205 decodeFrame (via fixtures expected) vs ports/report.mjs',
    );
  }
  for (const v of doc.frames ?? []) {
    if (!v.frame) continue;
    record(
      'report/positive',
      v.id,
      { decision: 'accept', reason: null },
      iosReportVerify(v.frame, ctx),
      androidReportVerify(v.frame, ctx),
      'core/reports/report.mjs:205 decodeFrame vs ports/report.mjs',
    );
  }
}

// MARK: - suite: Android's two report decoders against core (vector path vs shipped wire path)

function suiteAndroidReportPaths() {
  const doc = read('core/reports/traces/report_vectors.json');
  const ctx = { orgKeys: { 1: doc.keys.org_key_id_1_pk } };
  for (const v of doc.decode_errors ?? []) {
    const expected = v.expected?.ok === false ? { decision: 'drop', reason: v.expected.reason } : { decision: 'accept', reason: null };
    record(
      'report/vector-path',
      v.id,
      expected,
      androidVectorDecode(v.frame, ctx), // ReportProtocol.decodeFrame — what ReportProtocolTest replays
      androidReportVerify(v.frame, ctx), // FrameCodec.decode + OrgKeyStore.verifyBroadcast — the BLE pipeline
      'ReportProtocol.kt:343 vs FrameCodec.kt:208+OrgKeyStore.kt:106',
    );
  }
}

// MARK: - suite: constructed REPORT frames outside the festival bbox (the corpus cannot reach this)

/**
 * Every corpus REPORT sits inside the Nibiru bbox, so the multi-venue divergence is invisible to all three
 * test suites. These frames are built with core's own encoder and its own micro-degree rounding, so the only
 * variable is the bounds predicate: nibiru (core, iOS) vs nibiru+halo (Android ReportProtocol.kt:86-90).
 */
function suiteReportBounds() {
  const keys = coreReport.keyFromSeed('17e94fdb99ebc269e5c550ac04ac44403fc61ce7cd4fd7137a268171f9da9f84');
  const build = (lat, lon, extra = {}) => {
    const latE6 = coreReport.toMicro(lat);
    const lonE6 = coreReport.toMicro(lon);
    const payload = coreReport.encodeReportPayload({
      category: 1,
      latE6,
      lonE6,
      reporterPk: keys.publicKey,
    });
    const header = coreReport.encodeHeader({
      msgId: Buffer.from('a1b2c3d4e5f60718', 'hex'),
      createdAt: 1797064800,
      ttlSec: 1800,
      srcId: coreReport.srcIdFor(keys.publicKey),
      payloadLen: payload.length,
      ...extra.header,
    });
    const sig = crypto.sign(null, coreReport.signedBytes(header, payload), keys.privateKey);
    return Buffer.concat([header, payload, sig]).toString('hex');
  };
  const ctx = { orgKeys: { 1: 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a' } };

  record(
    'report/bounds',
    'nibiru_inside_control',
    referenceReportVerify(build(43.96585, 28.64305), ctx),
    iosReportVerify(build(43.96585, 28.64305), ctx),
    androidReportVerify(build(43.96585, 28.64305), ctx),
    'core inBounds report.mjs:92 vs IssueReports.swift:78 vs ReportProtocol.kt:195',
  );
  // Sala Halo (fixtures/map/venues.json second venue): inside Android's VENUE_BOUNDS, outside core/iOS bbox.
  record(
    'report/bounds',
    'sala_halo_second_venue',
    referenceReportVerify(build(44.4752, 26.069), ctx),
    iosReportVerify(build(44.4752, 26.069), ctx),
    androidReportVerify(build(44.4752, 26.069), ctx),
    'core report.mjs:92 (nibiru only) vs ReportProtocol.kt:70-90 (nibiru+halo)',
  );
  // Just outside the halo selection_bbox too: everyone must reject.
  record(
    'report/bounds',
    'outside_both_bboxes',
    referenceReportVerify(build(44.5, 26.2), ctx),
    iosReportVerify(build(44.5, 26.2), ctx),
    androidReportVerify(build(44.5, 26.2), ctx),
    'control: outside every venue',
  );
}

// MARK: - suite: HEATMAP future-dated frames (clock-skew grace differs between the ports)

/**
 * Android caps the HEATMAP grace at 60 s inside the relay pipeline (RelayEngine.kt:335-338); iOS uses the
 * single 300 s §6.1 constant (RelayEngine.swift:353-357) and lets the heatmap store apply 60 s later. The
 * levels end up unreachable on both sides, but the *frame* is relayed by iOS and dropped by Android, so the
 * LOG-v1 counters and the store's `future_timestamp` path see different inputs.
 */
function suiteHeatSkew() {
  const keys = coreHeat.keyFromSeed('9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60');
  const createdAt = 1797064800;
  const frame = coreHeat.buildHeatmapFrame({
    keyId: 1,
    privateKey: keys.privateKey,
    publicKey: keys.publicKey,
    msgId: Buffer.from('a1a2a3a4a5a6a7a8', 'hex'),
    snapshotAt: createdAt,
    ttlSec: 300,
    levels: Array(32).fill(null),
  });
  const verify = (f) => {
    if (!srcIdFor(keys.publicKey).equals(f.srcId)) return { ok: false, reason: 'organizer_source' };
    return ed25519Verify(keys.publicKey, signedBytesOf(f), f.signature) ? { ok: true } : { ok: false, reason: 'bad_signature' };
  };
  for (const skew of [61, 200]) {
    // The frame is dated `skew` seconds in the FUTURE relative to the receiver's clock.
    const now = createdAt - skew;
    record(
      'heat/future',
      `future_${skew}s`,
      { decision: 'accept', reason: null, text: 'accept (store rejects later: future_timestamp)' },
      iosPipeline(frame, now, { seen: new Set(), verify }).verdict,
      androidPipeline(frame, now, { seen: new Set(), verify }).verdict,
      'RelayEngine.swift:353 (300 s) vs RelayEngine.kt:335-338 (60 s for HEATMAP)',
    );
  }
}

// MARK: - suite: HLL registers (core/signal/hll.mjs vs both ports)

function suiteHll() {
  const devices = [
    'AA:BB:CC:DD:EE:FF',
    '11-22-33-44-55-66',
    'aa:bb:cc:00:11:22',
    'de:ad:be:ef:00:01',
    'c0:ff:ee:00:00:01',
    '  aa:bb:cc:dd:ee:ff  ',
    'FF:FF:FF:FF:FF:FF',
  ];
  const core = new Sketch(11, coreRho64);
  const ios = new Sketch(11, iosRho64);
  const android = new Sketch(11, coreRho64); // Android rho64 iterates width-1..0, same as core
  for (const d of devices) {
    const bytes = normalizeBleAddress(d);
    core.add(bytes);
    ios.add(bytes);
    android.add(bytes);
  }
  const asHex = (s) => s.toBytes().toString('hex');
  record('hll/registers', 'device_set_7_registers', asHex(core), asHex(ios), asHex(android),
    'core/signal/hll.mjs:113 add vs SignalBridge.swift:576 / HyperLogLog.kt:159', 'value');
  const est = (s) => s.estimate().toFixed(12);
  record('hll/registers', 'device_set_7_estimate', est(core), est(ios), est(android),
    'core/signal/hll.mjs:204 estimate vs SignalBridge.swift / HyperLogLog.kt:188', 'value');

  // rho64 edge: a value whose set bit lies ABOVE `width` (unreachable through add(), reachable through the
  // public helper). core/Android ignore the high bits; iOS's leadingZeroBitCount arithmetic goes negative.
  const value = 1n << 20n;
  const width = 12;
  record('hll/rho64', 'high_bit_above_width', String(coreRho64(value, width)), String(iosRho64(value, width)),
    String(coreRho64(value, width)), 'core/signal/hll.mjs:87 vs SignalBridge.swift:560 vs HyperLogLog.kt:90', 'value');
}

// MARK: - suite: SAS / pairing proofs (fixtures/ble-v1.3.json)

function suiteSas() {
  const fx = read('fixtures/ble-v1.3.json');
  const got = referenceSasFromFixture(fx);
  for (const [name, expected] of [
    ['legitimate_a_b', fx.sas_vectors.legitimate_a_b.sas_code],
    ['mitm_attacker_keys_same_token_and_nonce', fx.sas_vectors.mitm_attacker_keys_same_token_and_nonce.sas_code],
  ]) {
    const actual = name.startsWith('mitm') ? got.mitm : got.legitimate;
    record('sas/fixture', name, { decision: 'accept', reason: null, text: expected }, { decision: 'accept', reason: null, text: actual }, { decision: 'accept', reason: null, text: actual },
      'fixtures/ble-v1.3.json sas_vectors re-derived from test_keys; PairingCrypto.swift:352 / V13Crypto.kt:94', 'value');
  }
}

// MARK: - suite: MEET-1 link line (core/meet/meet_link.mjs vs both ports)

function suiteMeet() {
  const doc = read('core/meet/traces/meet_link_vectors.json');
  const ref = meetReference;
  const port = meetPorts; // transcribed iOS MeetLink.swift + Android MeetLinkCodec.kt (identical logic)

  for (const v of doc.format ?? []) {
    const { sentence, poi, lat, lon } = v.input;
    let core;
    try {
      core = { decision: 'accept', reason: null, text: ref.formatMessage(sentence, poi, lat, lon).message };
    } catch (e) {
      core = { decision: 'drop', reason: 'format_error', text: 'error' };
    }
    const p = port.formatMessage(sentence, poi, lat, lon);
    const ptxt = p.error ? { decision: 'drop', reason: p.error, text: p.error } : { decision: 'accept', reason: null, text: p.message };
    // expected from the vector
    const exp = v.expected.message
      ? { decision: 'accept', reason: null, text: v.expected.message }
      : { decision: 'drop', reason: v.expected.error, text: v.expected.error };
    record('meet/format', v.id, exp, ptxt, ptxt, 'core/meet/meet_link.mjs:62 vs MeetLink.swift:109 / MeetLinkCodec.kt:104', 'value');
  }
  for (const v of doc.format_errors ?? []) {
    const { sentence, poi, lat, lon } = v.input;
    let core;
    try {
      core = { decision: 'accept', reason: null, text: ref.formatLink(poi, lat, lon) };
    } catch (e) {
      core = { decision: 'drop', reason: 'format_error', text: 'error' };
    }
    const p = port.formatLink(poi, lat, lon);
    const ptxt = p.error ? { decision: 'drop', reason: p.error, text: p.error } : { decision: 'accept', reason: null, text: p.link };
    const exp = { decision: 'drop', reason: v.expected.error, text: v.expected.error };
    record('meet/errors', v.id, exp, ptxt, ptxt, 'core/meet/meet_link.mjs:49 vs MeetLink.swift:95 / MeetLinkCodec.kt:87', 'value');
  }
  for (const v of doc.parse ?? []) {
    const core = ref.parseMessage(v.text);
    const p = port.parseMessage(v.text);
    const coreV = core
      ? { decision: 'accept', reason: null, text: `${core.poiId}|${core.lat}|${core.lon}|${core.sentence}` }
      : { decision: 'accept', reason: null, text: 'null' };
    const pV = p
      ? { decision: 'accept', reason: null, text: `${p.poiId}|${p.lat}|${p.lon}|${p.sentence}` }
      : { decision: 'accept', reason: null, text: 'null' };
    record('meet/parse', v.id, coreV, pV, pV, 'core/meet/meet_link.mjs:87 vs MeetLink.swift:135 / MeetLinkCodec.kt:134', 'value');
  }
}

// MARK: - main

suiteWire();
suiteReports();
suiteAndroidReportPaths();
suiteReportBounds();
suiteHeatSkew();
suiteHll();
suiteSas();
suiteMeet();

const failures = results.filter((r) => !r.agree);
const bySuite = new Map();
for (const r of results) {
  const s = bySuite.get(r.suite) ?? { total: 0, diverged: 0 };
  s.total += 1;
  if (!r.agree) s.diverged += 1;
  bySuite.set(r.suite, s);
}

if (ARGS.has('--json')) {
  console.log(JSON.stringify({ suites: Object.fromEntries(bySuite), failures, all: results }, null, 2));
} else {
  for (const [suite, s] of bySuite) {
    console.log(`${suite.padEnd(18)} ${String(s.total - s.diverged).padStart(3)}/${String(s.total).padStart(3)} agree`);
  }
  if (failures.length) {
    console.log('\nDIVERGENCES (core | ios | android):');
    for (const f of failures) {
      console.log(`  ${f.suite} / ${f.vector}`);
      console.log(`    core    ${f.core.text}${f.core.where ? '  (' + f.core.where + ')' : ''}`);
      console.log(`    ios     ${f.ios.text}${f.ios.where ? '  (' + f.ios.where + ')' : ''}`);
      console.log(`    android ${f.android.text}${f.android.where ? '  (' + f.android.where + ')' : ''}`);
      console.log(`    ${f.citations}`);
    }
  }
  if (ARGS.has('--verbose')) {
    console.log('\nall vectors:');
    for (const r of results) console.log(`  ${r.agree ? 'ok  ' : 'DIFF'} ${r.suite}/${r.vector}: ${r.core.text} | ${r.ios.text} | ${r.android.text}`);
  }
}
process.exitCode = failures.length ? 1 : 0;
