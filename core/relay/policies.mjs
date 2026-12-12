/**
 * TE-1 policy hooks (docs/research/transport-efficiency.md §4). Every knob is local relay policy: no byte on
 * the air changes, and old and new phones interoperate. `makePolicy({})` with every option off is identical
 * to BASELINE_POLICY.
 *
 * Engine hooks (core/relay/engine.mjs):
 *   - dupSuppress   §4.1  counter-based suppression: after C duplicate receptions of a msg_id we hold as a
 *                         relay copy, offer it to its dst only (BCAST: higher threshold).
 *   - copyBudget    §4.2  per-relay copy budget L shrinking with density (local spray-and-wait); relayed
 *                         BCAST is unlimited below the high-density point, then a log2(density) fanout (§4.3).
 *   - supersede     §4.3  purge queued stage updates superseded by a newer one for the same stage.
 *   - quotas        §4.4  eviction classes own > dst-waiting > other relayed, per-src_id cap.
 * Scheduler knobs (core/relay/sim.mjs connection layer):
 *   - rank          §4.5  connection targets: dst first, then most offerable frames, then RSSI above a floor,
 *                         with an exploration share.
 *   - identityThrottle §4.6 cap identity-read connects at high density, strongest unknowns first.
 */

import { BASELINE_POLICY } from './engine.mjs';

const NO_DROP = Object.freeze({ drop: [], refuse: false });

/** L(density): linear from `low.L` at `low.density` neighbours to `high.L` at `high.density`, clamped. */
export function copyBudgetFor(density, { low, high }) {
  if (density <= low.density) return low.L;
  if (density >= high.density) return high.L;
  const f = (density - low.density) / (high.density - low.density);
  return Math.max(high.L, Math.round(low.L + f * (high.L - low.L)));
}

export function bcastFanoutFor(density, min = 2) {
  return Math.max(min, Math.ceil(Math.log2(Math.max(1, density) + 1)));
}

function evictionClass(entry) {
  if (entry.own) return 2;
  const f = entry.frame;
  if (f.type !== 'BCAST' && f.hop >= f.maxHops) return 1; // waiting for its dst (store-carry-forward)
  return 0;
}

export function makePolicy(opts = {}) {
  const { name = 'custom', dupSuppress = null, copyBudget = null, supersede = false, quotas = null } = opts;
  const policy = { ...BASELINE_POLICY, name };

  if (dupSuppress) {
    policy.onDuplicate = (entry) => {
      entry.dupCount++;
    };
  }

  if (dupSuppress || copyBudget) {
    policy.offer = (entry, peerId, ctx) => {
      const f = entry.frame;
      if (entry.own || f.dst === peerId) return true; // origin copies and dst delivery are never limited
      if (dupSuppress) {
        const c = f.type === 'BCAST' ? dupSuppress.bcastC : dupSuppress.C;
        if (entry.dupCount >= c) return false;
      }
      if (copyBudget) {
        const density = ctx.density ?? 0;
        // BCAST must reach everyone (§4.3): no budget until the crowd is dense, then a log2(density) fanout.
        const budget =
          f.type === 'BCAST'
            ? density >= copyBudget.high.density
              ? bcastFanoutFor(density)
              : Infinity
            : copyBudgetFor(density, copyBudget);
        if (entry.nonDstSends >= budget) return false;
      }
      return true;
    };
  }

  if (supersede || quotas) {
    policy.dropBeforeEnqueue = (queue, frame, own) => {
      const drop = [];
      if (supersede && frame.type === 'BCAST' && frame.stage != null) {
        for (const e of queue) {
          const g = e.frame;
          if (g.type !== 'BCAST' || g.stage !== frame.stage) continue;
          if (g.createdAt > frame.createdAt) return { drop: [], refuse: true }; // we already hold a newer one
          if (g.createdAt < frame.createdAt) drop.push(e);
        }
      }
      if (quotas && !own) {
        const same = queue.filter((e) => !e.own && e.frame.src === frame.src && !drop.includes(e));
        if (same.length >= quotas.perSourceCap) {
          let victim = same[0];
          for (const e of same) if (e.expiresAt < victim.expiresAt) victim = e;
          drop.push(victim);
        }
      }
      return drop.length ? { drop, refuse: false } : NO_DROP;
    };
  }

  if (quotas) {
    policy.evictIndex = (queue, incoming) => {
      // Lowest class first; within a class the source holding the most entries, then soonest expiry.
      const counts = new Map();
      for (const e of queue) if (!e.own) counts.set(e.frame.src, (counts.get(e.frame.src) ?? 0) + 1);
      let best = -1;
      let key = null;
      for (let i = 0; i < queue.length; i++) {
        const e = queue[i];
        const k = [evictionClass(e), -(counts.get(e.frame.src) ?? 0), e.expiresAt];
        if (key === null || k[0] < key[0] || (k[0] === key[0] && (k[1] < key[1] || (k[1] === key[1] && k[2] < key[2])))) {
          best = i;
          key = k;
        }
      }
      // Never evict an own frame for a relayed one; refuse the relayed frame instead.
      if (key && key[0] === 2 && !incoming.own) return -1;
      return best;
    };
  }

  return Object.freeze(policy);
}

export const BASELINE_SCHED = Object.freeze({ rank: false, identityThrottle: null });

/** Named presets used by run_sim.mjs and the tests. */
export const PRESETS = Object.freeze({
  baseline: { engine: BASELINE_POLICY, sched: BASELINE_SCHED },
  suppress: {
    engine: makePolicy({ name: 'suppress', dupSuppress: { C: 2, bcastC: 4 } }),
    sched: BASELINE_SCHED,
  },
  budget: {
    engine: makePolicy({
      name: 'budget',
      copyBudget: { low: { density: 10, L: 4 }, high: { density: 50, L: 1 } },
    }),
    sched: BASELINE_SCHED,
  },
  queue: {
    engine: makePolicy({ name: 'queue', supersede: true, quotas: { perSourceCap: 16 } }),
    sched: BASELINE_SCHED,
  },
  sched: {
    engine: BASELINE_POLICY,
    sched: { rank: true, explorationSlots: 1, rssiFloorDbm: -88, identityThrottle: { density: 30, minIntervalSec: 2.5 } },
  },
  te1: {
    engine: makePolicy({
      name: 'te1',
      dupSuppress: { C: 2, bcastC: 4 },
      copyBudget: { low: { density: 10, L: 4 }, high: { density: 50, L: 1 } },
      supersede: true,
      quotas: { perSourceCap: 16 },
    }),
    sched: { rank: true, explorationSlots: 1, rssiFloorDbm: -88, identityThrottle: { density: 30, minIntervalSec: 2.5 } },
  },
  /** te1 with a copy budget of 2 (not 1) in dense crowds: trades some transfers for latency. */
  te1_l2: {
    engine: makePolicy({
      name: 'te1_l2',
      dupSuppress: { C: 2, bcastC: 4 },
      copyBudget: { low: { density: 10, L: 4 }, high: { density: 50, L: 2 } },
      supersede: true,
      quotas: { perSourceCap: 16 },
    }),
    sched: { rank: true, explorationSlots: 1, rssiFloorDbm: -88, identityThrottle: { density: 30, minIntervalSec: 2.5 } },
  },
  /** te1_l2 without identity-read throttling (ranking kept): isolates what the throttle costs in latency. */
  te1_l2_nothrottle: {
    engine: makePolicy({
      name: 'te1_l2_nothrottle',
      dupSuppress: { C: 2, bcastC: 4 },
      copyBudget: { low: { density: 10, L: 4 }, high: { density: 50, L: 2 } },
      supersede: true,
      quotas: { perSourceCap: 16 },
    }),
    sched: { rank: true, explorationSlots: 1, rssiFloorDbm: -88, identityThrottle: null },
  },
});
