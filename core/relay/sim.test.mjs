import test from 'node:test';
import assert from 'node:assert/strict';

import { DedupSet, OutboundQueue, simulate } from './sim.mjs';

const small = { density: 10, horizonSec: 30, seed: 3, messagesPerNode: 1, broadcasts: 1 };

test('same seed + config is deterministic', () => {
  assert.deepEqual(simulate(small), simulate(small));
});

test('baseline delivers messages and produces RECEIPT anti-packets', () => {
  const r = simulate(small);
  assert.ok(r.delivered > 0, 'at least one MSG delivered');
  assert.ok(r.deliveryRatio > 0.5, `delivery ratio ${r.deliveryRatio}`);
  assert.ok(r.receipts > 0, 'at least one receipt reached the sender');
});

test('optimized policy cuts connections and duplicate transfers at density 50', () => {
  const base = simulate({ density: 50, horizonSec: 40, seed: 5 });
  const opt = simulate({ density: 50, horizonSec: 40, seed: 5, policy: 'optimized' });
  assert.ok(opt.deliveryRatio >= base.deliveryRatio - 0.01, 'delivery does not regress');
  assert.ok(opt.connections < base.connections, `${opt.connections} < ${base.connections}`);
  assert.ok(opt.duplicateTransfers < base.duplicateTransfers, 'duplicate transfers drop');
  assert.ok(opt.msgDuplicateTransfers < base.msgDuplicateTransfers, 'MSG duplicates drop');
  assert.ok(opt.transfers < base.transfers, 'total transfers drop');
});

test('optimized policy keeps delivery at high density while throttling identity reads', () => {
  const base = simulate({ density: 200, horizonSec: 25, seed: 7, messagesPerNode: 1, broadcasts: 0 });
  const opt = simulate({
    density: 200,
    horizonSec: 25,
    seed: 7,
    messagesPerNode: 1,
    broadcasts: 0,
    policy: 'optimized',
  });
  assert.ok(opt.deliveryRatio >= base.deliveryRatio - 0.01, 'no delivery regression');
  assert.ok(opt.identityConnections < base.identityConnections, 'identity reads throttled');
  assert.ok(opt.connectionsPerDelivered < base.connectionsPerDelivered, 'fewer connections per delivered MSG');
});

test('baseline queue evicts the earliest-expiring frame', () => {
  const q = new OutboundQueue(2, { nodeId: 1, policy: 'baseline' });
  q.enqueue({ id: 'a', expiresAt: 10, type: 'MSG', origin: 0, dst: 1, hop: 1 });
  q.enqueue({ id: 'b', expiresAt: 30, type: 'MSG', origin: 0, dst: 1, hop: 1 });
  q.enqueue({ id: 'c', expiresAt: 40, type: 'MSG', origin: 0, dst: 1, hop: 1 });
  assert.deepEqual(q.entries.map((f) => f.id).sort(), ['b', 'c']);
});

test('optimized queue keeps own traffic over relay traffic when full', () => {
  const q = new OutboundQueue(1, { nodeId: 1, policy: 'optimized' });
  const own = { id: 'own', expiresAt: 20, type: 'MSG', origin: 1, dst: 9, hop: 0 };
  const relay = { id: 'relay', expiresAt: 30, type: 'MSG', origin: 2, dst: 9, hop: 1 };
  assert.equal(q.enqueue(own), true);
  assert.equal(q.enqueue(relay), false, 'relay cannot evict own');
  assert.equal(q.entries[0].id, 'own');
  const q2 = new OutboundQueue(1, { nodeId: 1, policy: 'optimized' });
  assert.equal(q2.enqueue(relay), true);
  assert.equal(q2.enqueue(own), true, 'own evicts relay');
  assert.equal(q2.entries[0].id, 'own');
});

test('dedup set caps entries by earliest expiry', () => {
  const seen = new DedupSet(2);
  seen.add('a', 10);
  seen.add('b', 20);
  seen.add('c', 30);
  assert.equal(seen.size, 2);
  assert.equal(seen.has('a', 5), false, 'a was evicted');
  assert.equal(seen.has('b', 5), true);
  assert.equal(seen.has('c', 5), true);
});

test('optimized queue purges superseded stage updates', () => {
  const q = new OutboundQueue(8, { nodeId: 1, policy: 'optimized' });
  q.enqueue({ id: 'old', type: 'BCAST', stage: 'Main Stage', createdAt: 10, expiresAt: 100, origin: 0, dst: 'all', hop: 0 });
  q.enqueue({ id: 'other', type: 'BCAST', stage: 'Second Stage', createdAt: 10, expiresAt: 100, origin: 0, dst: 'all', hop: 0 });
  const removed = q.supersedeBcast('Main Stage', 20);
  assert.equal(removed, 1);
  assert.deepEqual(q.entries.map((f) => f.id), ['other']);
});
