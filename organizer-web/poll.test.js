import test from "node:test";
import assert from "node:assert/strict";

import { createPoller } from "./poll.js";

/** Deterministic clock + timer queue so polling can be tested without real waiting. */
function fakeClock() {
  let now = 0;
  let seq = 0;
  const queue = [];
  const flush = async () => {
    for (let i = 0; i < 12; i += 1) await new Promise((resolve) => setImmediate(resolve));
  };
  return {
    now: () => now,
    timers: {
      setTimeout(fn, ms) {
        seq += 1;
        queue.push({ id: seq, at: now + ms, fn });
        return seq;
      },
      clearTimeout(id) {
        const index = queue.findIndex((entry) => entry.id === id);
        if (index >= 0) queue.splice(index, 1);
      },
    },
    pending: () => queue.map((entry) => entry.at - now),
    async advance(ms) {
      const target = now + ms;
      for (;;) {
        const due = queue.filter((entry) => entry.at <= target).sort((a, b) => a.at - b.at)[0];
        if (!due) break;
        queue.splice(queue.indexOf(due), 1);
        now = due.at;
        due.fn();
        await flush();
      }
      now = target;
      await flush();
    },
    async flush() {
      await flush();
    },
  };
}

test("a healthy poll schedules the next refresh 5 s later", async () => {
  const clock = fakeClock();
  let runs = 0;
  const statuses = [];
  const poller = createPoller({
    run: async () => { runs += 1; },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
    onStatus: (status) => statuses.push(status),
  });

  poller.start();
  await clock.flush();
  assert.equal(runs, 1, "the first poll runs immediately");
  assert.deepEqual(clock.pending(), [5000]);
  assert.equal(statuses.at(-1).state, "live");

  await clock.advance(5000);
  assert.equal(runs, 2);
  await clock.advance(5000);
  assert.equal(runs, 3);
  assert.equal(statuses.at(-1).state, "live");
});

test("failed polls back off exponentially and recover on the first success", async () => {
  const clock = fakeClock();
  let attempts = 0;
  const statuses = [];
  const poller = createPoller({
    run: async () => {
      attempts += 1;
      if (attempts <= 3) throw new Error("network down");
    },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
    onStatus: (status) => statuses.push(status),
  });

  poller.start();
  await clock.flush();
  assert.equal(attempts, 1);
  assert.equal(poller.failures, 1);
  assert.deepEqual(clock.pending(), [5000], "first failure retries at the normal cadence");
  assert.equal(statuses.at(-1).state, "offline", "nothing has ever succeeded");

  await clock.advance(5000);
  assert.equal(attempts, 2);
  assert.deepEqual(clock.pending(), [10000], "second failure doubles the wait");
  assert.equal(statuses.at(-1).failures, 2);

  await clock.advance(10000);
  assert.equal(attempts, 3);
  assert.deepEqual(clock.pending(), [20000]);

  await clock.advance(20000);
  assert.equal(attempts, 4);
  assert.equal(poller.failures, 0);
  assert.equal(statuses.at(-1).state, "live");
  assert.deepEqual(clock.pending(), [5000], "healthy interval resumes after a success");
});

test("consecutive failures keep reporting a stale desk while backoff grows to the cap", async () => {
  const clock = fakeClock();
  const statuses = [];
  const poller = createPoller({
    run: async () => { throw new Error("nope"); },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
    onStatus: (status) => statuses.push(status),
  });
  poller.start();
  await clock.flush();
  for (let i = 0; i < 6; i += 1) await clock.advance(60000);
  assert.ok(clock.pending()[0] <= 60000, "the delay never exceeds the 60 s cap");
  assert.equal(statuses.at(-1).state, "offline");
  assert.ok(statuses.every((status) => status.stale === true));
});

test("poll cycles never overlap when a request is slow", async () => {
  const clock = fakeClock();
  let inFlight = 0;
  let maxInFlight = 0;
  let release = null;
  const poller = createPoller({
    run: async () => {
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      await new Promise((resolve) => { release = resolve; });
      inFlight -= 1;
    },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
  });

  poller.start();
  await clock.flush();
  assert.equal(maxInFlight, 1);
  poller.poke();
  await clock.flush();
  assert.equal(maxInFlight, 1, "a second tick is refused while one is in flight");
  release();
  await clock.flush();
  assert.equal(maxInFlight, 1);
});

test("an expired session stops the loop instead of hammering the API", async () => {
  const clock = fakeClock();
  let runs = 0;
  const poller = createPoller({
    run: async () => {
      runs += 1;
      const error = new Error("Session expired or unauthorized. Sign in again.");
      error.authExpired = true;
      throw error;
    },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
  });
  poller.start();
  await clock.flush();
  assert.equal(runs, 1);
  assert.equal(poller.running, false);
  assert.deepEqual(clock.pending(), [], "no retry is scheduled after a 401");
});

test("retry now cancels the pending backoff and polls immediately", async () => {
  const clock = fakeClock();
  let attempts = 0;
  const poller = createPoller({
    run: async () => {
      attempts += 1;
      if (attempts === 1) throw new Error("blip");
    },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
  });
  poller.start();
  await clock.flush();
  assert.deepEqual(clock.pending(), [5000]);

  poller.poke();
  await clock.flush();
  assert.equal(attempts, 2);
  assert.equal(poller.failures, 0);
  assert.deepEqual(clock.pending(), [5000]);
});

test("stop clears the pending timer so the desk goes quiet when hidden", async () => {
  const clock = fakeClock();
  let runs = 0;
  const poller = createPoller({
    run: async () => { runs += 1; },
    timers: clock.timers,
    now: clock.now,
    random: () => 0.5,
  });
  poller.start();
  await clock.flush();
  poller.stop();
  assert.deepEqual(clock.pending(), []);
  await clock.advance(60000);
  assert.equal(runs, 1, "nothing runs while the tab is hidden");
  assert.equal(poller.running, false);

  poller.start();
  await clock.flush();
  assert.equal(runs, 2, "resuming polls immediately");
});
