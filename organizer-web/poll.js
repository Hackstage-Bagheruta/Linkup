/**
 * LinkUp organizer desk - polling loop.
 *
 * CONTRACT v0 asks the desk to refresh every 5 s and to back off exponentially when a poll
 * fails. Timers and the clock are injected so `node --test` can drive this without waiting
 * real seconds, and the loop never overlaps itself: a slow request just delays the next tick.
 */

import { BACKOFF, POLL_INTERVAL_MS, connectionState, nextBackoffDelay } from "./domain.js";

const defaultTimers = {
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (handle) => clearTimeout(handle),
};

/**
 * @param {object} options
 * @param {Function} options.run async poll task; throw to signal a failed cycle
 * @param {number} [options.intervalMs] healthy-cycle interval (5000)
 * @param {object} [options.timers] { setTimeout, clearTimeout }
 * @param {Function} [options.now] clock in ms
 * @param {Function} [options.onStatus] receives the connection state after every cycle
 * @param {object} [options.backoff] backoff tuning (see domain.BACKOFF)
 * @param {Function} [options.random] jitter source
 */
export function createPoller({
  run,
  intervalMs = POLL_INTERVAL_MS,
  timers = defaultTimers,
  now = Date.now,
  onStatus = () => {},
  backoff = BACKOFF,
  random = Math.random,
  immediate = true,
} = {}) {
  if (typeof run !== "function") throw new Error("createPoller needs a run function");

  let running = false;
  let timer = null;
  let failures = 0;
  let lastSuccessTs = null;
  let lastError = null;
  let lastResult = null;
  let inFlight = false;
  let nextDelayMs = null;

  const status = (extra = {}) => connectionState({
    lastSuccessTs,
    now: now(),
    intervalMs,
    failures,
    ...extra,
  });

  function publish(extra = {}) {
    const snapshot = status(extra);
    onStatus({ ...snapshot, lastError, nextDelayMs });
    return snapshot;
  }

  function schedule(delayMs) {
    if (!running) return;
    nextDelayMs = delayMs;
    timer = timers.setTimeout(() => {
      timer = null;
      void tick();
    }, delayMs);
  }

  function delayForCycle() {
    return failures === 0 ? intervalMs : nextBackoffDelay(failures, { ...backoff, random });
  }

  async function tick() {
    if (!running || inFlight) return;
    inFlight = true;
    try {
      lastResult = await run();
      failures = 0;
      lastSuccessTs = now();
      lastError = null;
    } catch (error) {
      failures += 1;
      lastError = error;
      if (error?.authExpired) {
        inFlight = false;
        stop();
        publish();
        return;
      }
    } finally {
      inFlight = false;
    }
    if (!running) return;
    const delayMs = delayForCycle();
    publish();
    schedule(delayMs);
  }

  function start() {
    if (running) return status();
    running = true;
    failures = 0;
    publish();
    if (immediate) void tick();
    else schedule(intervalMs);
    return status();
  }

  function stop() {
    running = false;
    if (timer !== null) {
      timers.clearTimeout(timer);
      timer = null;
    }
    nextDelayMs = null;
    return status();
  }

  /** Manual "retry now" - cancels the pending timer and polls immediately. */
  function poke() {
    if (!running) return status();
    if (timer !== null) {
      timers.clearTimeout(timer);
      timer = null;
    }
    void tick();
    return status();
  }

  return {
    start,
    stop,
    poke,
    status,
    get failures() {
      return failures;
    },
    get lastError() {
      return lastError;
    },
    get lastResult() {
      return lastResult;
    },
    get running() {
      return running;
    },
    get nextDelayMs() {
      return nextDelayMs;
    },
  };
}
