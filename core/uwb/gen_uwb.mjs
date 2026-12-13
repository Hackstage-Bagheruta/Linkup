#!/usr/bin/env node
/**
 * UWB capability-contract vectors (task edb9c2c7, Phase 0).
 * Writes core/uwb/traces/uwb_vectors.json; `--check` verifies it is current.
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  UWB,
  UWB_REASONS,
  applyFix,
  displayState,
  fallbackState,
  negotiate,
  normalizeCapability,
} from './uwb.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const VECTORS_PATH = path.resolve(__dirname, './traces/uwb_vectors.json');

const cap = (overrides = {}) => ({
  mode: 'android-jetpack',
  apiLevel: 34,
  hardware: true,
  permission: 'granted',
  distance: true,
  direction: true,
  securityApproved: false,
  ...overrides,
});

const apple = (overrides = {}) => cap({ mode: 'apple-ni-peer', apiLevel: null, ...overrides });
const accessory = (overrides = {}) => cap({ mode: 'ni-accessory-compatible', apiLevel: 36, securityApproved: true, ...overrides });

function negotiationVectors() {
  const cases = [
    { id: 'android-ok', local: cap(), remote: cap(), context: { authenticatedOob: true }, expected: { useUwb: true, mode: 'android-jetpack', reason: 'ok', measurements: { distance: true, direction: true } } },
    { id: 'apple-ok', local: apple(), remote: apple(), context: { authenticatedOob: true }, expected: { useUwb: true, mode: 'apple-ni-peer', reason: 'ok', measurements: { distance: true, direction: true } } },
    { id: 'accessory-ok', local: accessory(), remote: accessory(), context: { authenticatedOob: true }, expected: { useUwb: true, mode: 'ni-accessory-compatible', reason: 'ok', measurements: { distance: true, direction: true } } },
    { id: 'accessory-needs-security', local: accessory({ securityApproved: false }), remote: accessory(), context: { authenticatedOob: true }, expected: { useUwb: false, mode: 'none', reason: 'security_review', measurements: { distance: false, direction: false } } },
    { id: 'mode-mismatch', local: cap(), remote: apple(), context: { authenticatedOob: true }, expected: { useUwb: false, mode: 'none', reason: 'mode_mismatch', measurements: { distance: false, direction: false } } },
    { id: 'permission-denied', local: cap(), remote: cap({ permission: 'denied' }), context: { authenticatedOob: true }, expected: { useUwb: false, mode: 'none', reason: 'permission', measurements: { distance: false, direction: false } } },
    { id: 'no-hardware', local: cap(), remote: cap({ hardware: false }), context: { authenticatedOob: true }, expected: { useUwb: false, mode: 'none', reason: 'unsupported', measurements: { distance: false, direction: false } } },
    { id: 'no-oob', local: cap(), remote: cap(), context: {}, expected: { useUwb: false, mode: 'none', reason: 'oob', measurements: { distance: false, direction: false } } },
    { id: 'background', local: cap(), remote: cap(), context: { authenticatedOob: true, appForeground: false }, expected: { useUwb: false, mode: 'none', reason: 'foreground_only', measurements: { distance: false, direction: false } } },
    { id: 'radar-closed', local: cap(), remote: cap(), context: { authenticatedOob: true, radarOpen: false }, expected: { useUwb: false, mode: 'none', reason: 'foreground_only', measurements: { distance: false, direction: false } } },
    { id: 'no-consent', local: cap(), remote: cap(), context: { authenticatedOob: true, consent: false }, expected: { useUwb: false, mode: 'none', reason: 'consent', measurements: { distance: false, direction: false } } },
    // Exactly on the Jetpack floor. The literal 31 is deliberate: it must NOT be written as
    // UWB.minAndroidApi, or a moved floor would move the input together with the rule and this case
    // could never disagree with it (see the PROBES entry in tools/vector_dependency.test.mjs).
    { id: 'android-at-floor', local: cap({ apiLevel: 31 }), remote: cap(), context: { authenticatedOob: true }, expected: { useUwb: true, mode: 'android-jetpack', reason: 'ok', measurements: { distance: true, direction: true } } },
    { id: 'android-too-old', local: cap({ apiLevel: 30 }), remote: cap(), context: { authenticatedOob: true }, expected: { useUwb: false, mode: 'none', reason: 'unsupported', measurements: { distance: false, direction: false } } },
    { id: 'accessory-too-old', local: accessory({ apiLevel: 35 }), remote: accessory(), context: { authenticatedOob: true }, expected: { useUwb: false, mode: 'none', reason: 'unsupported', measurements: { distance: false, direction: false } } },
    { id: 'distance-only', local: cap({ direction: false }), remote: cap(), context: { authenticatedOob: true }, expected: { useUwb: true, mode: 'android-jetpack', reason: 'ok', measurements: { distance: true, direction: false } } },
    { id: 'no-measurements', local: cap({ distance: false, direction: false }), remote: cap(), context: { authenticatedOob: true }, expected: { useUwb: true, mode: 'android-jetpack', reason: 'ok', measurements: { distance: false, direction: false } } },
  ];
  return cases.map((entry) => ({
    ...entry,
    local: normalizeCapability(entry.local),
    remote: normalizeCapability(entry.remote),
    actual: negotiate(entry.local, entry.remote, entry.context),
  }));
}

function fixVectors() {
  const cases = [
    { id: 'fresh-direction', fix: { observedAt: 1000, distanceM: 12.4, directionDeg: 90 }, nowSec: 1002, maxAgeSec: 3 },
    { id: 'fresh-edge', fix: { observedAt: 1000, distanceM: 3, directionDeg: 0 }, nowSec: 1003, maxAgeSec: 3 },
    { id: 'stale', fix: { observedAt: 1000, distanceM: 12, directionDeg: 90 }, nowSec: 1004, maxAgeSec: 3 },
    { id: 'future-is-stale', fix: { observedAt: 1001, distanceM: 12, directionDeg: 90 }, nowSec: 1000, maxAgeSec: 3 },
    { id: 'distance-only', fix: { observedAt: 1000, distanceM: 7.5, directionDeg: null }, nowSec: 1001, maxAgeSec: 3 },
    { id: 'no-fix', fix: null, nowSec: 1001, maxAgeSec: 3 },
  ];
  return cases.map((entry) => ({ ...entry, actual: applyFix(entry.fix, entry.nowSec, { maxAgeSec: entry.maxAgeSec }) }));
}

function fallbackVectors() {
  const cases = [
    { id: 'ble-nearby', bleSeenAgoSec: 10, lastSeenAgoSec: 300 },
    { id: 'ble-edge', bleSeenAgoSec: 60, lastSeenAgoSec: null },
    { id: 'last-seen-minutes', bleSeenAgoSec: 61, lastSeenAgoSec: 125 },
    { id: 'last-seen-now', bleSeenAgoSec: null, lastSeenAgoSec: 20 },
    { id: 'nothing', bleSeenAgoSec: null, lastSeenAgoSec: null },
  ];
  return cases.map((entry) => ({ ...entry, actual: fallbackState(entry) }));
}

function displayVectors() {
  const cases = [
    { id: 'fresh-uwb-wins', uwbFix: { observedAt: 1000, distanceM: 5, directionDeg: 45 }, nowSec: 1001, bleSeenAgoSec: 5, lastSeenAgoSec: 30 },
    { id: 'fresh-distance-only', uwbFix: { observedAt: 1000, distanceM: 5, directionDeg: null }, nowSec: 1001, bleSeenAgoSec: 5, lastSeenAgoSec: 30 },
    { id: 'stale-uwb-ble', uwbFix: { observedAt: 1000, distanceM: 5, directionDeg: 45 }, nowSec: 1010, bleSeenAgoSec: 12, lastSeenAgoSec: 40 },
    { id: 'stale-uwb-last-seen', uwbFix: { observedAt: 1000, distanceM: 5, directionDeg: 45 }, nowSec: 1010, bleSeenAgoSec: 70, lastSeenAgoSec: 130 },
    { id: 'stale-uwb-nothing', uwbFix: { observedAt: 1000, distanceM: 5, directionDeg: 45 }, nowSec: 1010, bleSeenAgoSec: null, lastSeenAgoSec: null },
  ];
  return cases.map((entry) => ({ ...entry, actual: displayState(entry) }));
}

export function buildVectors() {
  return {
    spec: 'UWB capability contract v1 (task edb9c2c7, Phase 0)',
    constants: {
      modes: UWB.modes,
      min_android_api: UWB.minAndroidApi,
      min_accessory_api: UWB.minAccessoryApi,
      max_fix_age_sec: UWB.maxFixAgeSec,
      fallback_seen_sec: UWB.fallbackSeenSec,
      permissions: UWB.permissions,
      reasons: UWB_REASONS,
    },
    negotiation: negotiationVectors(),
    fixes: fixVectors(),
    fallbacks: fallbackVectors(),
    display: displayVectors(),
  };
}

function main() {
  const args = process.argv.slice(2);
  const text = `${JSON.stringify(buildVectors(), null, 2)}\n`;
  if (args.includes('--check')) {
    if (!fs.existsSync(VECTORS_PATH)) {
      console.error(`${VECTORS_PATH} missing; run node core/uwb/gen_uwb.mjs`);
      process.exit(1);
    }
    if (fs.readFileSync(VECTORS_PATH, 'utf8') !== text) {
      console.error('uwb_vectors.json is stale; run node core/uwb/gen_uwb.mjs');
      process.exit(1);
    }
    console.log('uwb_vectors.json up to date');
    return;
  }
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, text);
  console.log(`wrote ${VECTORS_PATH}`);
}

if (import.meta.url === `file://${process.argv[1]}`) main();
