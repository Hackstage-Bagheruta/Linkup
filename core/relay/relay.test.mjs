import assert from 'node:assert/strict';
import { test } from 'node:test';

import { BASELINE_POLICY, BROADCAST_ID, RELAY_CONSTANTS, RelayNode } from './engine.mjs';
import { PRESETS, bcastFanoutFor, copyBudgetFor, makePolicy } from './policies.mjs';
import { mulberry32, percentile, runSim } from './sim.mjs';

let seq = 0;
function msg(over = {}) {
  return {
    msgId: `t${++seq}`,
    type: 'MSG',
    needsReceipt: true,
    hop: 0,
    maxHops: 2,
    src: 'A',
    dst: 'D',
    trace: [],
    createdAt: 100,
    ttl: 3600,
    bytes: 330,
    ...over,
  };
}
const bcast = (over = {}) => msg({ type: 'BCAST', needsReceipt: false, dst: BROADCAST_ID, ttl: 1800, ...over });

// ---------------------------------------------------------------------------------------------------------
// Engine = shipping RelayEngine behaviour

test('relays at hop < max_hops with the relay appended to the trace, not at hop == max_hops', () => {
  const b = new RelayNode('B');
  assert.equal(b.receive(msg(), 100).outcome, 'relay');
  assert.deepEqual(b.queue[0].frame.trace, ['B']);
  assert.equal(b.queue[0].frame.hop, 1);

  const c = new RelayNode('C');
  assert.equal(c.receive(msg({ hop: 1, trace: ['B'] }), 100).outcome, 'relay');
  assert.equal(c.queue[0].frame.hop, 2);

  const e = new RelayNode('E');
  assert.equal(e.receive(msg({ hop: 2, trace: ['B', 'C'] }), 100).outcome, 'drop:cannotRelay');
  assert.equal(e.queue.length, 0);
});

test('never relays its own frames, frames it already relayed, or frames addressed to it', () => {
  const b = new RelayNode('B');
  assert.equal(b.receive(msg({ src: 'B' }), 100).outcome, 'drop:cannotRelay');
  assert.equal(b.receive(msg({ hop: 1, trace: ['B'] }), 100).outcome, 'drop:cannotRelay');
  const d = new RelayNode('D');
  const r = d.receive(msg(), 100);
  assert.equal(r.outcome, 'deliver');
  assert.equal(d.queue.length, 1, 'only the RECEIPT is queued');
  assert.equal(d.queue[0].frame.type, 'RECEIPT');
});

test('duplicates are dropped and never enqueued twice; expired frames are dropped', () => {
  const b = new RelayNode('B');
  const f = msg();
  b.receive(f, 100);
  assert.equal(b.receive({ ...f, hop: 1, trace: ['X'] }, 101).outcome, 'drop:duplicate');
  assert.equal(b.queue.length, 1);
  assert.equal(new RelayNode('B').receive(msg({ createdAt: 0, ttl: 10 }), 11).outcome, 'drop:expired');
});

test('eligibility: sent_to, src and trace excluded; hop-2 MSG only to dst; hop-2 BCAST to everyone', () => {
  const n = new RelayNode('N');
  n.receive(msg({ hop: 1, trace: ['B'] }), 100); // queued at hop 2
  assert.equal(n.eligible('X', 100).length, 0, 'hop-2 MSG not offered to a non-dst peer');
  assert.equal(n.eligible('D', 100).length, 1);
  assert.equal(n.eligible('A', 100).length, 0, 'src');
  assert.equal(n.eligible('B', 100).length, 0, 'trace');

  const m = new RelayNode('M');
  m.receive(bcast({ hop: 1, trace: ['B'] }), 100);
  assert.equal(m.eligible('X', 100).length, 1, 'BCAST at hop 2 still pushed to all');

  const o = new RelayNode('O');
  o.receive(msg(), 100);
  const id = o.queue[0].frame.msgId;
  o.markSent(id, 'X');
  assert.equal(o.eligible('X', 100).length, 0);
  assert.equal(o.eligible('Y', 100).length, 1);
});

test('dst == peer first, then insertion order', () => {
  const n = new RelayNode('N');
  n.receive(msg({ dst: 'P1' }), 100);
  n.receive(msg({ dst: 'P2' }), 100);
  n.receive(msg({ dst: 'P3' }), 100);
  assert.deepEqual(n.eligible('P2', 100).map((e) => e.frame.dst), ['P2', 'P1', 'P3']);
});

test('the dst originates a RECEIPT; any node seeing it purges the acked MSG (anti-packet)', () => {
  const f = msg();
  const relay = new RelayNode('B');
  relay.receive(f, 100);
  const d = new RelayNode('D');
  const r = d.receive({ ...f, hop: 1, trace: ['B'] }, 101);
  assert.equal(r.receipt.type, 'RECEIPT');
  assert.equal(r.receipt.ackOf, f.msgId);
  assert.equal(r.receipt.dst, 'A');
  assert.equal(r.receipt.hop, 0);
  assert.equal(relay.receive(r.receipt, 102).outcome, 'relay');
  assert.ok(!relay.queue.some((e) => e.frame.msgId === f.msgId), 'MSG purged');
  assert.equal(relay.stats.receiptPurges, 1);
});

test('full queue evicts the soonest-expiring entry, even our own (shipping behaviour)', () => {
  const n = new RelayNode('N', { constants: { ...RELAY_CONSTANTS, queueCap: 3 } });
  n.originate(msg({ src: 'N', ttl: 50 }), 100); // own, expires soonest
  n.receive(msg({ ttl: 3600 }), 100);
  n.receive(msg({ ttl: 3600 }), 100);
  n.receive(msg({ ttl: 3600 }), 100);
  assert.equal(n.queue.length, 3);
  assert.equal(n.stats.evictedOwn, 1);
  assert.ok(n.queue.every((e) => !e.own));
});

test('hasEligible agrees with eligible() on random states (cache is a pure speed-up)', () => {
  const rand = mulberry32(7);
  for (const policy of [BASELINE_POLICY, PRESETS.te1.engine]) {
    const n = new RelayNode('N', { policy });
    const peers = ['A', 'B', 'C', 'D', 'E'];
    for (let step = 0; step < 400; step++) {
      const r = rand();
      const p = peers[Math.floor(rand() * peers.length)];
      if (r < 0.4) {
        const src = peers[Math.floor(rand() * peers.length)];
        n.receive(msg({ src, dst: peers[Math.floor(rand() * peers.length)], hop: Math.floor(rand() * 2) }), 100 + step);
      } else if (r < 0.7 && n.queue.length) {
        n.markSent(n.queue[Math.floor(rand() * n.queue.length)].frame.msgId, p);
      } else if (r < 0.8 && n.queue.length) {
        n.receive({ ...n.queue[Math.floor(rand() * n.queue.length)].frame, hop: 0, trace: [] }, 100 + step);
      }
      const ctx = { density: Math.floor(rand() * 60) };
      assert.equal(n.hasEligible(p, 100 + step, ctx), n.eligible(p, 100 + step, ctx).length > 0, `step ${step}`);
    }
  }
});

// ---------------------------------------------------------------------------------------------------------
// TE-1 policies

test('copy budget interpolates with density; BCAST fanout is log2', () => {
  const cfg = { low: { density: 10, L: 4 }, high: { density: 50, L: 1 } };
  assert.equal(copyBudgetFor(5, cfg), 4);
  assert.equal(copyBudgetFor(30, cfg), 3);
  assert.equal(copyBudgetFor(200, cfg), 1);
  assert.equal(bcastFanoutFor(1), 2);
  assert.equal(bcastFanoutFor(200), 8);
});

test('dup suppression: after C duplicates a relay copy goes to its dst only; own frames unaffected', () => {
  const policy = makePolicy({ dupSuppress: { C: 2, bcastC: 4 } });
  const n = new RelayNode('N', { policy });
  const f = msg();
  n.receive(f, 100);
  n.originate(msg({ src: 'N', dst: 'Z' }), 100);
  n.receive({ ...f, hop: 1, trace: ['X'] }, 101);
  assert.equal(n.eligible('Y', 101).length, 2, 'one duplicate: still offered');
  n.receive({ ...f, hop: 1, trace: ['W'] }, 102);
  assert.deepEqual(n.eligible('Y', 102).map((e) => e.frame.src), ['N'], 'relay copy suppressed, own kept');
  assert.equal(n.eligible('D', 102).length, 2, 'dst still gets the suppressed copy');
});

test('copy budget: a hop-1 relay copy stops after L non-dst sends; dst still gets it', () => {
  const policy = makePolicy({ copyBudget: { low: { density: 10, L: 2 }, high: { density: 50, L: 1 } } });
  const n = new RelayNode('N', { policy });
  const f = msg();
  n.receive(f, 100);
  n.markSent(f.msgId, 'X');
  n.markSent(f.msgId, 'Y');
  assert.equal(n.eligible('Z', 100, { density: 5 }).length, 0);
  assert.equal(n.eligible('D', 100, { density: 5 }).length, 1);
});

test('supersession purges an older stage update and refuses an older one arriving later', () => {
  const policy = makePolicy({ supersede: true });
  const n = new RelayNode('N', { policy });
  n.receive(bcast({ stage: 1, createdAt: 100 }), 100);
  n.receive(bcast({ stage: 2, createdAt: 100 }), 100);
  n.receive(bcast({ stage: 1, createdAt: 200 }), 200);
  assert.deepEqual(n.queue.map((e) => [e.frame.stage, e.frame.createdAt]), [[2, 100], [1, 200]]);
  n.receive(bcast({ stage: 1, createdAt: 150 }), 201);
  assert.equal(n.queue.length, 2);
  assert.equal(n.stats.policyRefused, 1);
});

test('queue quotas: own frames survive relayed pressure; per-source cap', () => {
  const policy = makePolicy({ quotas: { perSourceCap: 2 } });
  const n = new RelayNode('N', { policy, constants: { ...RELAY_CONSTANTS, queueCap: 4 } });
  n.originate(msg({ src: 'N', ttl: 10 }), 100);
  for (const src of ['A', 'B', 'C', 'E', 'F']) n.receive(msg({ src, ttl: 3600 }), 100);
  assert.ok(n.queue.some((e) => e.own), 'own frame kept although it expires soonest');
  assert.equal(n.stats.evictedOwn, 0);

  const q = new RelayNode('Q', { policy });
  for (let k = 0; k < 4; k++) q.receive(msg({ src: 'A', ttl: 1000 + k }), 100);
  assert.equal(q.queue.filter((e) => e.frame.src === 'A').length, 2);
});

// ---------------------------------------------------------------------------------------------------------
// Simulator

const small = { crowd: { neighbours: 10, nodes: 40 }, traffic: { durationSec: 400, trafficUntilSec: 250 } };

test('percentile is nearest-rank', () => {
  assert.equal(percentile([1, 2, 3, 4], 0.5), 2);
  assert.equal(percentile([1, 2, 3, 4], 0.95), 4);
  assert.equal(percentile([], 0.5), null);
});

test('the simulator is deterministic for a seed', () => {
  const a = runSim({ seed: 3, ...small });
  const b = runSim({ seed: 3, ...small });
  assert.deepEqual(a, b);
  assert.notDeepEqual(runSim({ seed: 4, ...small }).raw, a.raw);
});

test('baseline floods: high delivery, most transfers are duplicates', () => {
  const r = runSim({ seed: 1, ...small });
  assert.ok(r.msgs > 10);
  assert.ok(r.deliveryRatio >= 0.9, `delivery ${r.deliveryRatio}`);
  assert.ok(r.dupTransferShare > 0.5, `dup share ${r.dupTransferShare}`);
  assert.ok(r.bcastCoverage >= 0.9, `bcast coverage ${r.bcastCoverage}`); // offline phones can miss an update
});

test('TE-1 cuts transfers per message while keeping delivery', () => {
  const base = runSim({ seed: 1, ...small });
  const te1 = runSim({ seed: 1, ...small, policy: PRESETS.te1 });
  assert.ok(te1.transfersPerMsg < base.transfersPerMsg * 0.6, `${te1.transfersPerMsg} vs ${base.transfersPerMsg}`);
  assert.ok(te1.deliveryRatio >= base.deliveryRatio - 0.05, `${te1.deliveryRatio} vs ${base.deliveryRatio}`);
});
