#!/usr/bin/env node
/**
 * ANNOUNCE-KEY: turn the single checked-in trust-anchor fixture into the two DEBUG-build artifacts.
 *
 *   fixtures/org/desk_key.debug.json          <- one source of truth (provenance lives here)
 *        |
 *        +-> android/app/src/debug/assets/org_keys.json                     (DEBUG source set only)
 *        +-> ios/LinkUp/Protocol/DeskTrustAnchor.generated.swift            (#if DEBUG only)
 *
 * Nothing is ever written into a shipping source set: `android/app/src/main/` keeps `[]` and
 * `ios/LinkUp/Resources/` keeps `[]`. That is the security property this task must not weaken, and
 * ReleaseTrustAnchorTest.kt / tools/org/org_trust_anchor.test.mjs fail if it is ever violated.
 *
 *   node tools/org/debug_trust_anchor.mjs            # write the artifacts
 *   node tools/org/debug_trust_anchor.mjs --check     # fail if they drifted from the fixture
 *
 * key_id 1 is refused on purpose: it is the bundled demo key (Android debug asset + iOS #if DEBUG
 * fallback), and no file may silently take that slot away from the phone-to-phone organizer demo.
 * A desk that really signs with key_id 1 is trusted at RUNTIME through the existing QR/paste import,
 * which asks the attendee to confirm the replacement.
 */

import { fileURLToPath } from 'node:url';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { keyFromSeed, srcIdFor } from '../../core/reports/report.mjs';

const REPO = fileURLToPath(new URL('../..', import.meta.url));
const ARGV = process.argv.slice(2);
/** --fixture <path> lets the tests validate refusal paths without touching the checked-in file. */
const FIXTURE = (() => {
  const i = ARGV.indexOf('--fixture');
  return i === -1 ? path.join(REPO, 'fixtures/org/desk_key.debug.json') : path.resolve(ARGV[i + 1]);
})();
const DRY_RUN = ARGV.includes('--dry-run');
const ANDROID_ASSET = path.join(REPO, 'android/app/src/debug/assets/org_keys.json');
const IOS_SOURCE = path.join(REPO, 'ios/LinkUp/Protocol/DeskTrustAnchor.generated.swift');
const SCHEMA = 'linkup-org-debug-trust-anchor-v1';

/** The bundled RFC 8032 demo key. Present in every debug build; never in release. */
const DEMO_KEY = Object.freeze({
  key_id: 1,
  pk: 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
  label: 'LinkUp Demo Organizer (RFC 8032 Test Key 1) — debug only',
});

const HEX64 = /^[0-9a-f]{64}$/;

function fail(message) {
  process.stderr.write(`debug_trust_anchor: ${message}\n`);
  process.exit(1);
}

function readFixture() {
  if (!fs.existsSync(FIXTURE)) fail(`missing ${path.relative(REPO, FIXTURE)}`);
  let doc;
  try {
    doc = JSON.parse(fs.readFileSync(FIXTURE, 'utf8'));
  } catch (err) {
    fail(`fixtures/org/desk_key.debug.json is not valid JSON: ${err.message}`);
    return null;
  }
  if (doc.schema !== SCHEMA) fail(`schema must be ${SCHEMA}, got ${JSON.stringify(doc.schema)}`);
  if (!doc.desk || typeof doc.desk !== 'object') fail('fixture has no desk block');
  if (!doc.test_key || typeof doc.test_key !== 'object') fail('fixture has no test_key block');
  return doc;
}

/** Validates the desk slot and returns the organizer key it describes, or null when unset. */
function deskKey(doc) {
  const desk = doc.desk;
  if (desk.pk_hex === null || desk.pk_hex === undefined || desk.pk_hex === '') {
    if (desk.src_id_hex) fail('desk.src_id_hex is set but desk.pk_hex is empty');
    return null;
  }
  const pk = String(desk.pk_hex).toLowerCase();
  if (!HEX64.test(pk)) fail(`desk.pk_hex must be 64 lowercase hex characters, got ${JSON.stringify(desk.pk_hex)}`);
  if (!Number.isInteger(desk.key_id) || desk.key_id < 2 || desk.key_id > 8) {
    fail(`desk.key_id must be 2..8 (got ${JSON.stringify(desk.key_id)}): key_id 1 is the bundled demo key — `
      + 'trust a key_id-1 desk at runtime through the QR/paste import instead, or run the dev desk with ORG_SIGNING_KEY_ID=2..8');
  }
  const derived = srcIdFor(Buffer.from(pk, 'hex')).toString('hex');
  if (desk.src_id_hex && String(desk.src_id_hex).toLowerCase() !== derived) {
    fail(`desk.src_id_hex ${desk.src_id_hex} does not equal SHA-256(pk)[0..8] ${derived}`);
  }
  if (typeof desk.label !== 'string' || desk.label.trim() === '') {
    fail('desk.label must be a non-empty string: the attendee sees it in the confirmation dialog');
  }
  if (typeof desk.source !== 'string' || desk.source.trim() === '') {
    fail('desk.source must say where the key came from (host + command), so the anchor is auditable');
  }
  return { key_id: desk.key_id, pk, label: desk.label.trim(), src_id: derived };
}

function testKey(doc) {
  const t = doc.test_key;
  if (!HEX64.test(String(t.seed_hex))) fail('test_key.seed_hex must be 64 lowercase hex characters');
  const derivedPk = keyFromSeed(t.seed_hex).publicKey.toString('hex');
  if (String(t.pk_hex).toLowerCase() !== derivedPk) {
    fail(`test_key.pk_hex does not match test_key.seed_hex (expected ${derivedPk})`);
  }
  const derivedSrc = srcIdFor(Buffer.from(derivedPk, 'hex')).toString('hex');
  if (String(t.src_id_hex).toLowerCase() !== derivedSrc) {
    fail(`test_key.src_id_hex does not match SHA256(test_key.pk_hex)[0..8] (expected ${derivedSrc})`);
  }
  if (!Number.isInteger(t.key_id) || t.key_id < 1 || t.key_id > 8 || t.key_id === 1) {
    fail('test_key.key_id must be 2..8 so it can never collide with the bundled demo key');
  }
  return { key_id: t.key_id, pk: derivedPk, src_id: derivedSrc, label: String(t.label ?? '') };
}

function androidAsset(doc, desk) {
  const entries = [{ ...DEMO_KEY }];
  if (desk) entries.push({ key_id: desk.key_id, pk: desk.pk, label: desk.label });
  return `${JSON.stringify(entries, null, 2)}\n`;
}

function iosSource(doc, desk) {
  const rows = desk
    ? `        DeskTrustAnchorDebug.Key(keyId: ${desk.key_id}, publicKeyHex: "${desk.pk}", label: ${JSON.stringify(desk.label)}),\n`
    : '';
  return `// GENERATED FILE — DO NOT EDIT.
// Source: fixtures/org/desk_key.debug.json   Generator: tools/org/debug_trust_anchor.mjs
// Check:  node tools/org/debug_trust_anchor.mjs --check
//
// ANNOUNCE-KEY: DEBUG-ONLY organizer trust anchors. Everything here is inside \`#if DEBUG\`, so a
// release build compiles none of it and ios/LinkUp/Resources/org_keys.json stays \`[]\` (the security
// property: a shipped app trusts no organizer until the attendee confirms one).
#if DEBUG
import Foundation

public enum DeskTrustAnchorDebug {
    public struct Key: Sendable {
        public let keyId: UInt8
        public let publicKeyHex: String
        public let label: String

        public init(keyId: UInt8, publicKeyHex: String, label: String) {
            self.keyId = keyId
            self.publicKeyHex = publicKeyHex
            self.label = label
        }
    }

    /// Empty unless fixtures/org/desk_key.debug.json#desk names a real desk key (key_id 2..8).
    public static let keys: [Key] = [
${rows}    ]
}
#endif
`;
}

const doc = readFixture();
const desk = deskKey(doc);
testKey(doc);

const wanted = new Map([
  [ANDROID_ASSET, androidAsset(doc, desk)],
  [IOS_SOURCE, iosSource(doc, desk)],
]);

const checkOnly = ARGV.includes('--check');
let drifted = 0;

for (const [file, content] of wanted) {
  if (DRY_RUN) continue;
  const current = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : null;
  const rel = path.relative(REPO, file);
  if (current === content) continue;
  if (checkOnly) {
    drifted += 1;
    process.stderr.write(`${rel}: out of sync with fixtures/org/desk_key.debug.json\n`);
    continue;
  }
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
  process.stdout.write(`wrote ${rel}\n`);
}

if (checkOnly) {
  if (drifted > 0) fail(`${drifted} generated artifact(s) drifted; run node tools/org/debug_trust_anchor.mjs`);
  process.stdout.write('generated artifacts are in sync with fixtures/org/desk_key.debug.json\n');
  process.exit(0);
}

// The release invariant is asserted here as well as in the tests: this tool must never have touched it.
for (const releasePath of [
  path.join(REPO, 'android/app/src/main/assets/org_keys.json'),
  path.join(REPO, 'ios/LinkUp/Resources/org_keys.json'),
]) {
  const rel = path.relative(REPO, releasePath);
  if (!fs.existsSync(releasePath)) fail(`${rel} is missing`);
  if (fs.readFileSync(releasePath, 'utf8').trim() !== '[]') {
    fail(`${rel} must stay [] — a shipping build trusts no organizer by default`);
  }
}

if (desk) {
  process.stdout.write(`debug trust anchor: key_id ${desk.key_id}, pk ${desk.pk}, src_id ${desk.src_id}\n`);
} else {
  process.stdout.write('debug trust anchor: desk slot empty — debug builds trust only the demo key (key_id 1)\n');
}
process.stdout.write('release trigger is empty (android/src/main + ios/Resources org_keys.json == [])\n');
