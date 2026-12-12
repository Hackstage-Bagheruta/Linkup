import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { UWB, UWB_REASONS, applyFix, displayState, fallbackState, negotiate, normalizeCapability } from './uwb.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.resolve(__dirname, './traces/uwb_vectors.json'), 'utf8'));

test('constants expose the contract thresholds', () => {
  assert.equal(vectors.constants.modes.androidJetpack, 'android-jetpack');
  assert.equal(vectors.constants.min_android_api, 31);
  assert.equal(vectors.constants.min_accessory_api, 36);
  assert.equal(vectors.constants.max_fix_age_sec, 3);
  assert.equal(vectors.constants.fallback_seen_sec, 60);
  assert.deepEqual(vectors.constants.reasons, [...UWB_REASONS]);
});

test('negotiation vectors are exact', () => {
  for (const entry of vectors.negotiation) {
    const actual = negotiate(entry.local, entry.remote, entry.context);
    assert.deepEqual(actual, entry.expected, entry.id);
  }
});

test('negotiation never starts UWB without foreground, consent, OOB and both permissions', () => {
  const base = normalizeCapability({ mode: 'android-jetpack', apiLevel: 34, hardware: true, permission: 'granted', distance: true, direction: true });
  assert.equal(negotiate(base, base, {}).reason, 'oob');
  assert.equal(negotiate(base, base, { authenticatedOob: true, appForeground: false }).reason, 'foreground_only');
  assert.equal(negotiate(base, base, { authenticatedOob: true, radarOpen: false }).reason, 'foreground_only');
  assert.equal(negotiate(base, { ...base, permission: 'denied' }, { authenticatedOob: true }).reason, 'permission');
  assert.equal(negotiate(base, base, { authenticatedOob: true }).useUwb, true);
});

test('capability validation rejects malformed tuples', () => {
  assert.throws(() => normalizeCapability(null), RangeError);
  assert.throws(() => normalizeCapability({ mode: 'fira' }), RangeError);
  assert.throws(() => normalizeCapability({ permission: 'maybe' }), RangeError);
  assert.throws(() => normalizeCapability({ apiLevel: 31.5 }), RangeError);
  assert.throws(() => normalizeCapability({ apiLevel: -1 }), RangeError);
});

test('fix freshness vectors and future timestamps', () => {
  for (const entry of vectors.fixes) {
    assert.deepEqual(applyFix(entry.fix, entry.nowSec, { maxAgeSec: entry.maxAgeSec }), entry.actual, entry.id);
  }
  const future = applyFix({ observedAt: 1001, distanceM: 5, directionDeg: 10 }, 1000);
  assert.equal(future.state, 'stale');
  assert.equal(future.directionDeg, null);
  assert.equal(future.showDirection, false);
  assert.throws(() => applyFix({ observedAt: 1, distanceM: -1 }, 2), RangeError);
  assert.throws(() => applyFix({ observedAt: 1, distanceM: 2, directionDeg: 360 }, 2), RangeError);
});

test('fallback and display vectors keep BLE as the universal fallback', () => {
  for (const entry of vectors.fallbacks) {
    assert.deepEqual(fallbackState(entry), entry.actual, entry.id);
  }
  for (const entry of vectors.display) {
    const { actual, ...input } = entry;
    assert.deepEqual(displayState(input), actual, entry.id);
  }
  const fresh = displayState({ uwbFix: { observedAt: 1000, distanceM: 4, directionDeg: 12 }, nowSec: 1001, bleSeenAgoSec: 3, lastSeenAgoSec: 20 });
  assert.equal(fresh.source, 'uwb');
  assert.equal(fresh.precise, true);
  assert.equal(fresh.showDirection, true);
  const stale = displayState({ uwbFix: { observedAt: 1000, distanceM: 4, directionDeg: 12 }, nowSec: 1010, bleSeenAgoSec: 10, lastSeenAgoSec: 20 });
  assert.equal(stale.source, 'ble-rssi');
  assert.equal(stale.showDirection, false);
  assert.equal(stale.distanceM, null);
});
