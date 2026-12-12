import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { buildSeed } from './generate_seed.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const seedPath = path.join(__dirname, 'fixtures/seed.json');
const seed = JSON.parse(fs.readFileSync(seedPath, 'utf8'));

const CATEGORY_CODES = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];

test('the fixture is deterministic and the generator --check agrees', () => {
  assert.deepEqual(buildSeed(), seed);
  const out = execFileSync(process.execPath, [path.join(__dirname, 'generate_seed.mjs'), '--check'], {
    cwd: path.resolve(__dirname, '..'),
    encoding: 'utf8',
  });
  assert.match(out, /up to date/);
});

test('12-20 reports cover every LOW-6 category and each threshold band', () => {
  assert.ok(seed.reports.length >= 12 && seed.reports.length <= 20, `reports=${seed.reports.length}`);
  assert.deepEqual([...new Set(seed.reports.map((r) => r.category))].sort((a, b) => a - b), CATEGORY_CODES);
  assert.ok(seed.reports.some((r) => r.yes < r.threshold), 'below threshold');
  assert.ok(seed.reports.some((r) => r.yes === r.threshold), 'at threshold');
  assert.ok(seed.reports.some((r) => r.yes > r.threshold), 'above threshold');
  const statuses = new Set(seed.reports.map((r) => r.status));
  for (const status of ['active', 'escalated', 'expired', 'resolved']) assert.ok(statuses.has(status), status);
});

test('reports use the LOW-6 fields and never carry personal data', () => {
  for (const r of seed.reports) {
    assert.match(r.report_id, /^[0-9a-f]{16}$/);
    assert.match(r.lat, /^-?\d+\.\d{6}$/);
    assert.match(r.lon, /^-?\d+\.\d{6}$/);
    const lat = Number(r.lat);
    const lon = Number(r.lon);
    assert.ok(lat >= 43.945 && lat <= 43.985, `lat ${lat}`);
    assert.ok(lon >= 28.61 && lon <= 28.665, `lon ${lon}`);
    assert.ok(Number.isInteger(r.zone_id) && r.zone_id >= 0 && r.zone_id < 32);
    assert.equal(r.threshold, ['overcrowding', 'blocked_exit'].includes(r.category_id) ? 10 : [6, 7, 8, 9].includes(r.category) ? 25 : 3);
    for (const forbidden of ['note', 'photo', 'photo_url', 'severity', 'user_id', 'device_id', 'ip']) {
      assert.equal(Object.hasOwn(r, forbidden), false, `${r.report_id} has ${forbidden}`);
    }
  }
});

test('the heat fixture has all 32 zones and valid levels', () => {
  assert.equal(seed.heat.zones.length, 32);
  assert.deepEqual(seed.heat.zones.map((z) => z.zone_id), Array.from({ length: 32 }, (_, i) => i));
  for (const zone of seed.heat.zones) {
    assert.ok(zone.level === 15 || (zone.level >= 0 && zone.level <= 4), `level ${zone.level}`);
    assert.ok(Number.isInteger(zone.reporters) && zone.reporters >= 0);
  }
});

test('there are three announcements, including expired and zone-scoped ones', () => {
  assert.equal(seed.announcements.length, 3);
  const expired = seed.announcements.filter((a) => a.expires_ts < seed.generated_at);
  assert.equal(expired.length, 1);
  const scoped = seed.announcements.filter((a) => a.audience.kind === 'zones');
  assert.equal(scoped.length, 1);
  assert.ok(scoped[0].audience.zone_ids.length > 0);
  assert.ok(seed.announcements.some((a) => a.kind === 'alert'));
  assert.ok(seed.announcements.some((a) => a.kind === 'stage'));
  for (const a of seed.announcements) {
    assert.match(a.msg_id, /^[0-9a-f]{16}$/);
    assert.ok(a.key_id >= 1 && a.key_id <= 8);
    assert.ok(a.ttl_sec > 0);
    assert.equal(a.expires_ts, a.created_at + a.ttl_sec);
  }
});

test('venues/POIs include every status and stay tied to the bundled venue', () => {
  assert.equal(seed.venue.zone_count, 32);
  assert.equal(seed.venues.venue_id, seed.venue.venue_id);
  const statuses = new Set(seed.venues.pois.map((p) => p.status));
  for (const status of ['open', 'busy', 'closed', 'moved']) assert.ok(statuses.has(status), status);
  for (const poi of seed.venues.pois) {
    assert.ok(poi.poi_id && poi.name && poi.kind);
    assert.ok(poi.zone_id >= 0 && poi.zone_id < 32);
  }
});
