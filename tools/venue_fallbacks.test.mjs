/**
 * Venue fallback-catalog gate (follow-on from the halo P0, task 2722e9a4 findings).
 *
 * WHY: `fixtures/map/venues.json` has THREE consumers that are hand-maintained copies of the same numbers —
 * the two in-app fallback catalogs, `ios/LinkUp/Map/VenueCatalog.swift` (`fallbackDefault`) and
 * `android/app/src/main/java/org/linkup/app/map/VenueCatalog.kt` (`fallbackDefault()`), plus the fixture
 * itself. A venue move is therefore a three-edit change, and only the fixture is generated/checked: the P0
 * that moved Sala Halo to the real HALO Events Center (44.476798, 26.062843) needed an edit in each file by
 * hand. Venue ids and heatmap flags are covered by the port test suites; the COORDINATES were covered by
 * nothing, so a forgotten third edit would ship silently and be discovered only at the field, which is
 * exactly how the P0 was found ("the map shows the phone far from Halo").
 *
 * This gate reads the two Swift/Kotlin sources as text and compares the numbers they hardcode against
 * `fixtures/map/venues.json`. Node only, no build, no port code touched.
 *
 * Scope: it compares every venue a catalog DECLARES (center, bbox, selection_bbox), that the catalog invents
 * no venue id, and — since 79c8c709 closed the Android gap — that both catalogs declare EVERY venue in the
 * fixture. The presence assertion was deliberately left out while `VenueCatalog.kt fallbackDefault()` was
 * missing beach_please; it is in now that both ports declare all three venues, because a missing entry is
 * exactly the defect that made a Beach Please report unacceptable on a device without map/venues.json, and a
 * gate that cannot see it is a gate that cannot keep it closed.
 *
 * A parser that cannot find a block FAILS rather than reporting zero venues, so a refactor of either fallback
 * turns this red instead of silently checking nothing.
 *
 *   node --test tools/venue_fallbacks.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const FIXTURE = path.join(REPO, 'fixtures/map/venues.json');
const IOS = path.join(REPO, 'ios/LinkUp/Map/VenueCatalog.swift');
const ANDROID = path.join(REPO, 'android/app/src/main/java/org/linkup/app/map/VenueCatalog.kt');

const read = (p) => fs.readFileSync(p, 'utf8');
const num = (s) => Number(s);

/** `[a, b, c, d]` or `listOf(a, b, c, d)` -> [a, b, c, d] */
function numbers(raw) {
  const inner = raw.replace(/^listOf\(/, '').replace(/\)$/, '').replace(/^\[/, '').replace(/\]$/, '');
  return inner
    .split(',')
    .map((t) => t.trim())
    .filter((t) => t.length > 0)
    .map(num);
}

/** The fixture, as the shape the catalogs are compared against. */
function fixtureVenues() {
  const doc = JSON.parse(read(FIXTURE));
  const out = new Map();
  for (const v of doc.venues ?? []) {
    out.set(v.id, { center: v.center, bbox: v.bbox, selection_bbox: v.selection_bbox });
  }
  return out;
}

/**
 * Swift: `VenueEntry(id: "x", ..., center: [lon, lat], ..., bbox: [...], selectionBbox: [...])` inside
 * `static let fallbackDefault`.
 */
export function parseIosFallback(source) {
  const start = source.indexOf('static let fallbackDefault');
  assert.notEqual(start, -1, 'ios VenueCatalog.swift no longer has `static let fallbackDefault` — update this gate');
  const block = source.slice(start);
  const entries = new Map();
  for (const chunk of block.split(/VenueEntry\(/).slice(1)) {
    const id = /id:\s*"([^"]+)"/.exec(chunk);
    if (!id) continue;
    const pick = (re) => {
      const m = re.exec(chunk);
      return m ? numbers(m[1]) : null;
    };
    entries.set(id[1], {
      center: pick(/center:\s*\[([^\]]*)\]/),
      bbox: pick(/bbox:\s*\[([^\]]*)\]/),
      selection_bbox: pick(/selectionBbox:\s*\[([^\]]*)\]/),
    });
  }
  return entries;
}

/**
 * Kotlin: `VenueEntry(id = "x", ..., centerLon = .., centerLat = .., bbox = listOf(..),
 * selectionBbox = listOf(..))` inside `fun fallbackDefault()`.
 */
export function parseAndroidFallback(source) {
  const start = source.indexOf('fun fallbackDefault()');
  assert.notEqual(start, -1, 'android VenueCatalog.kt no longer has `fun fallbackDefault()` — update this gate');
  const end = source.indexOf('private fun readDoubleList', start);
  const block = source.slice(start, end === -1 ? undefined : end);
  const entries = new Map();
  for (const chunk of block.split(/VenueEntry\(/).slice(1)) {
    const id = /id\s*=\s*"([^"]+)"/.exec(chunk);
    if (!id) continue;
    const lon = /centerLon\s*=\s*(-?[\d.]+)/.exec(chunk);
    const lat = /centerLat\s*=\s*(-?[\d.]+)/.exec(chunk);
    const pick = (re) => {
      const m = re.exec(chunk);
      return m ? numbers(m[1]) : null;
    };
    entries.set(id[1], {
      center: lon && lat ? [num(lon[1]), num(lat[1])] : null,
      bbox: pick(/bbox\s*=\s*listOf\(([^)]*)\)/),
      selection_bbox: pick(/selectionBbox\s*=\s*listOf\(([^)]*)\)/),
    });
  }
  return entries;
}

function assertCatalogMatchesFixture(label, catalog, fixture) {
  assert.ok(catalog.size > 0, `${label}: parsed no venues at all — the parser is not checking anything`);
  for (const [id, got] of catalog) {
    const want = fixture.get(id);
    assert.ok(
      want,
      `${label}: invents venue "${id}", which fixtures/map/venues.json does not have — ` +
        'a fallback catalog may not contain a venue the fixture does not',
    );
    for (const field of ['center', 'bbox', 'selection_bbox']) {
      assert.ok(
        Array.isArray(got[field]) && got[field].length > 0,
        `${label}: venue "${id}" has no parsable ${field} — fields were renamed, update this gate`,
      );
      assert.deepEqual(
        got[field],
        want[field],
        `${label}: venue "${id}" ${field} is ${JSON.stringify(got[field])} but fixtures/map/venues.json says ` +
          `${JSON.stringify(want[field])}. A venue move is three edits: the fixture ` +
          '(tools/map/build_venues.py), then both fallback catalogs (iOS VenueCatalog.swift, ' +
          'Android VenueCatalog.kt). This one was forgotten.',
      );
    }
  }
}

test('the iOS fallback catalog hardcodes the fixture coordinates', () => {
  assertCatalogMatchesFixture('ios fallbackDefault', parseIosFallback(read(IOS)), fixtureVenues());
});

test('the Android fallback catalog hardcodes the fixture coordinates', () => {
  assertCatalogMatchesFixture('android fallbackDefault()', parseAndroidFallback(read(ANDROID)), fixtureVenues());
});

test('both fallback catalogs declare every venue in fixtures/map/venues.json', () => {
  // 79c8c709: the catalogs are the asset-missing path. A venue the fixture has and a catalog does not is a
  // venue the app cannot select or admit a report for when map/venues.json cannot be read.
  const declared = [...fixtureVenues().keys()].sort();
  const cases = [
    ['ios fallbackDefault', parseIosFallback(read(IOS))],
    ['android fallbackDefault()', parseAndroidFallback(read(ANDROID))],
  ];
  for (const [label, catalog] of cases) {
    assert.deepEqual(
      [...catalog.keys()].sort(),
      declared,
      `${label} declares ${JSON.stringify([...catalog.keys()].sort())} but fixtures/map/venues.json declares ` +
        `${JSON.stringify(declared)}. Both fallback catalogs must list every fixture venue; a missing venue ` +
        'is one the app cannot admit a report at with the venues asset unavailable.',
    );
  }
});

test('the parsers see the venues they are supposed to compare (negative control)', () => {
  // Without this, a rename in either source could make the two tests above pass by comparing nothing.
  const fixture = fixtureVenues();
  const ios = parseIosFallback(read(IOS));
  const android = parseAndroidFallback(read(ANDROID));
  assert.ok(
    ios.has('halo') && ios.has('nibiru') && ios.has('beach_please'),
    `ios fallback should declare nibiru, halo and beach_please, saw ${[...ios.keys()]}`,
  );
  assert.ok(
    android.has('halo') && android.has('nibiru') && android.has('beach_please'),
    `android fallback should declare nibiru, halo and beach_please, saw ${[...android.keys()]}`,
  );
  assert.ok(fixture.has('halo'), 'fixtures/map/venues.json must still declare halo');
  // And a deliberately wrong catalog must be rejected: the comparison is not a tautology.
  const wrong = new Map([['halo', { center: [0, 0], bbox: fixture.get('halo').bbox, selection_bbox: fixture.get('halo').selection_bbox }]]);
  assert.throws(() => assertCatalogMatchesFixture('control', wrong, fixture), /is \[0,0\] but fixtures\/map\/venues.json says/);
});
