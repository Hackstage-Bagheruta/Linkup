// Pure, device-free tests for the LinkUp §8 QR pairing payload — revision R2 (main@5f5b49a).
//
//   node --test tools/qr-audit/qr-pairing.test.mjs
//
// Scope: the string <-> payload codec on both platforms plus the app-level accept/refuse
// decision, and the source-level facts this audit depends on. No UI, no camera, no phone,
// no Gradle, no Xcode.
//
// Naming:
//   Fidelity  — the transcription reproduces expectations committed in the Swift/Kotlin suites.
//   Contract  — SPEC §8 requirements. Must pass before and after any fix.
//   Parity    — behaviours both platforms must share (§8 is one contract).
//   Pin       — documents TODAY's *divergent* behaviour, i.e. an open finding. A Pin is
//               expected to FAIL once the finding is fixed: update pin + finding together.
//   Guard     — source-level facts behind the audit's status table.
//
// R2 note: fix/qr-pairing (e990254) added pair?v=2 (pk/ik/t) and refused raw '+'/whitespace
// in n. R1 pins D6 (raw '+') and raw-space acceptance are now FIXED on both sides and are
// asserted as shared behaviour below; the surviving divergences are pins P1..P7.

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

import * as ios from './ios_qr.mjs';
import * as android from './android_qr.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = join(HERE, '..', '..');

const A = 'a1a1a1a1a1a1a1a1'; // SPEC §9 identity A
const A_BYTES = Uint8Array.from([0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1]);
const C = 'c3c3c3c3c3c3c3c3'; // SPEC §9 identity C (used as "own" id below)
const PK = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a'; // §7.2 test key 1
const EMOJI = '\u{1F3B5}';
const X25519_B64 = 'ERERERERERERERERERERERERERERERERERERERERERE';
const ED25519_B64 = 'IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI';
const TOKEN_B64 = 'MzMzMzMzMzMzMzMzMzMzMw';
const V2_KEYS = `&pk=${X25519_B64}&ik=${ED25519_B64}&t=${TOKEN_B64}`;

const pair = (q) => `linkup://pair?v=1&id=${A}&${q}`;
const pairV2 = (q) => `linkup://pair?v=2&id=${A}&${q}${V2_KEYS}`;

// ===========================================================================
// Fidelity — iOS transcription vs committed Swift expectations
// =============================================================================

test('Fidelity/iOS: v1 encode + decode round-trip (BLEFixturesTests.swift:128-136)', () => {
  const uri = ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Alex!' });
  assert.equal(uri, 'linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21');
  assert.deepEqual(ios.decodeURI(uri), { kind: 'pair', userId: A_BYTES, displayName: 'Alex!' });

  const spaceUri = ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Main Stage' });
  assert.ok(spaceUri.includes('Main%20Stage'));
  assert.ok(!spaceUri.includes('+'), 'space must be %20, never +');
  assert.equal(ios.decodeURI(spaceUri).displayName, 'Main Stage');
});

test('Fidelity/iOS: organizer round-trip (BLEFixturesTests.swift:140-143)', () => {
  const pkBytes = ios.dataFromHexString(PK);
  const uri = ios.encodeURI({ kind: 'org', keyId: 1, publicKey: pkBytes, label: 'Stage Ops' });
  const decoded = ios.decodeURI(uri);
  assert.equal(decoded.kind, 'org');
  assert.equal(decoded.keyId, 1);
  assert.equal(decoded.label, 'Stage Ops');
  assert.equal(ios.hexString(decoded.publicKey), PK);
});

test('Fidelity/iOS: base64url decoder is strict and canonical (IdentityCodec.swift:56-80)', () => {
  const bytes = Uint8Array.from({ length: 32 }, () => 0x11);
  assert.equal(ios.base64URLEncodedString(bytes), X25519_B64);
  assert.deepEqual(ios.dataFromBase64URLUnpadded(X25519_B64), bytes);
  assert.equal(ios.dataFromBase64URLUnpadded(`${X25519_B64}==`), null, 'padding must be refused');
  assert.equal(ios.dataFromBase64URLUnpadded(`${X25519_B64.slice(0, 42)}F`), null, 'non-canonical trailing bits');
  assert.equal(ios.dataFromBase64URLUnpadded('ERER+'), null, 'standard-base64 chars refused');
});

// ===========================================================================
// Fidelity — Android transcription vs committed Kotlin expectations
// =============================================================================

test('Fidelity/Android: encodeFriendPair (ProtocolEdgeCasesTest.kt:210)', () => {
  assert.equal(
    android.encodeFriendPair(A_BYTES, 'Alex Smith!'),
    'linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Smith%21',
  );
});

test('Fidelity/Android: encodeOrgKey (ProtocolEdgeCasesTest.kt:217)', () => {
  const pkBytes = Uint8Array.from(PK.match(/../g).map((h) => parseInt(h, 16)));
  assert.equal(android.encodeOrgKey(1, pkBytes, 'Main Org'), `linkup://org?v=1&kid=1&pk=${PK}&l=Main%20Org`);
});

test('Fidelity/Android: uppercase id + blank names rejected (ProtocolEdgeCasesTest.kt:456, Strictness:63-66)', () => {
  assert.equal(android.parse('linkup://pair?v=1&id=B2B2B2B2B2B2B2B2&n=Bob').ok, false);
  assert.equal(android.parse(pair('n=')).ok, false);
  assert.equal(android.parse(pair('n=%20%20')).ok, false);
  assert.equal(android.parse(`linkup://org?v=1&kid=1&pk=${PK}&l=`).ok, false);
});

// ===========================================================================
// Contract — SPEC §8.1/§8.2 (+ v1.3 pair v=2)
// ===========================================================================

test('Contract/iOS: %20 for space, lowercase hex id, 32-byte name cap', () => {
  assert.equal(
    ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Alex Doe!' }),
    `linkup://pair?v=1&id=${A}&n=Alex%20Doe%21`,
  );
  for (const bad of ['A1A1A1A1A1A1A1A1', 'a1a1', 'zzzzzzzzzzzzzzzz', '0000000000000000', 'ffffffffffffffff']) {
    assert.throws(() => ios.decodeURI(`linkup://pair?v=1&id=${bad}&n=Alex`),
      (e) => e.kind === 'invalidParameter' && e.detail === 'id', `accepted bad id ${bad}`);
  }
  assert.equal(ios.decodeURI(pair(`n=${'x'.repeat(32)}`)).displayName.length, 32);
  assert.throws(() => ios.decodeURI(pair(`n=${'x'.repeat(33)}`)), (e) => e.detail === 'n');
  assert.equal(ios.truncateDisplayName(EMOJI.repeat(9)), EMOJI.repeat(8));
});

test('Contract/iOS: version matrix — pair v1|v2, org v1 only', () => {
  assert.equal(ios.decodeURI(pair('n=Alex')).kind, 'pair');
  assert.equal(ios.decodeURI(pairV2('n=Alex')).kind, 'pairV2');
  for (const v of ['3', '01', '1.0', 'ONE']) {
    assert.throws(() => ios.decodeURI(`linkup://pair?v=${v}&id=${A}&n=Alex`),
      (e) => e.kind === 'unsupportedVersion', `v=${v} must be unsupported`);
  }
  assert.throws(() => ios.decodeURI(`linkup://org?v=2&kid=1&pk=${PK}&l=Ops`),
    (e) => e.kind === 'unsupportedVersion');
  // v=2 without key material is a *missing parameter*, not an unsupported version
  assert.throws(() => ios.decodeURI(`linkup://pair?v=2&id=${A}&n=Alex`),
    (e) => e.kind === 'missingParameter' && e.detail === 'pk');
});

test('Contract/iOS: pair v=2 key material is length- and canon-checked', () => {
  assert.throws(() => ios.decodeURI(`linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64.slice(0, 42)}&ik=${ED25519_B64}&t=${TOKEN_B64}`),
    (e) => e.detail === 'pk');
  assert.throws(() => ios.decodeURI(`linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64}&ik=${ED25519_B64.slice(0, 42)}&t=${TOKEN_B64}`),
    (e) => e.detail === 'ik');
  assert.throws(() => ios.decodeURI(`linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64}&ik=${ED25519_B64}&t=${TOKEN_B64.slice(0, 21)}`),
    (e) => e.detail === 't');
});

test('Contract/both: raw "+" and raw space in n are refused (v1.3 rule)', () => {
  for (const bad of [`linkup://pair?v=1&id=${A}&n=A+B`, `linkup://pair?v=1&id=${A}&n=Alex Doe`]) {
    assert.throws(() => ios.decodeURI(bad), (e) => e.detail === 'n', `iOS accepted ${bad}`);
    assert.equal(android.parse(bad).ok, false, `Android accepted ${bad}`);
  }
});

test('Contract/iOS: padded / newline-wrapped pasted URI still parses', () => {
  const result = ios.handleScannedQRURI(`  \n\t ${pair('n=Alex%21')} \n\n`, C);
  // v1 is refused at the app layer (keyless friend) — but it must parse, not error out.
  assert.equal(result.ok, false);
  assert.equal(result.message, 'Ask your friend to update LinkUp.');
  const v2 = ios.handleScannedQRURI(`  \n\t ${pairV2('n=Alex%21')} \n\n`, C);
  assert.equal(v2.ok, true);
  assert.equal(v2.outcome, 'start');
});

test('Contract/both: malformed payloads never throw out of the entry point', () => {
  const hostile = ['', 'linkup', 'linkup://', 'linkup://pair', 'linkup://pair?',
    pair('n=Alex&'), pair('n=Alex%2'), pair('n=%C0%AF'), pair('n=A&B')];
  for (const raw of hostile) {
    const i = ios.handleScannedQRURI(raw, C);
    assert.equal(i.ok, false, `iOS accepted ${JSON.stringify(raw)}`);
    assert.equal(typeof i.message, 'string');
    const a = android.importQrUri(raw, C);
    assert.equal(a.ok, false, `Android accepted ${JSON.stringify(raw)}`);
    assert.equal(typeof a.message, 'string');
  }
});

// ===========================================================================
// Parity — one shared contract; both platforms must agree
// ===========================================================================

const PARITY_VECTORS = [
  ['canonical v1', `linkup://pair?v=1&id=${A}&n=Alex%21`],
  ['%20 space', `linkup://pair?v=1&id=${A}&n=Alex%20Doe%21`],
  ['multi-byte percent-encoded', `linkup://pair?v=1&id=${A}&n=Ana%20%C8%98tefan`],
  ['raw space in n rejected', `linkup://pair?v=1&id=${A}&n=Ana Ștefan`],
  ['raw plus in n rejected', `linkup://pair?v=1&id=${A}&n=A+B`],
  ['encoded plus literal', `linkup://pair?v=1&id=${A}&n=A%2BB`],
  ['literal percent', `linkup://pair?v=1&id=${A}&n=100%25`],
  ['encoded equals', `linkup://pair?v=1&id=${A}&n=A%3DB`],
  ['extra parameter ignored', `linkup://pair?v=1&id=${A}&n=Alex&extra=1`],
  ['duplicate n last wins', `linkup://pair?v=1&id=${A}&n=First&n=Second`],
  ['32-byte name', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(32)}`],
  ['33-byte name rejected', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(33)}`],
  ['8 emoji = 32 bytes', `linkup://pair?v=1&id=${A}&n=${encodeURIComponent(EMOJI.repeat(8))}`],
  ['trailing slash on host', `linkup://pair/?v=1&id=${A}&n=Alex`],
  ['no query', 'linkup://pair'],
  ['empty query', 'linkup://pair?'],
  ['trailing &', `linkup://pair?v=1&id=${A}&n=Alex&`],
  ['field without =', `linkup://pair?v=1&id=${A}&n=Alex&junk`],
  ['uppercase scheme', `LINKUP://pair?v=1&id=${A}&n=Alex`],
  ['single slash', `linkup:/pair?v=1&id=${A}&n=Alex`],
  ['unknown host', `linkup://friend?v=1&id=${A}&n=Alex`],
  ['nested :// in name', `linkup://pair?v=1&id=${A}&n=http%3A%2F%2Fx`],
  ['v=3', `linkup://pair?v=3&id=${A}&n=Alex`],
  ['v=01', `linkup://pair?v=01&id=${A}&n=Alex`],
  ['v missing', `linkup://pair?id=${A}&n=Alex`],
  ['V=1 uppercase key', `linkup://pair?V=1&id=${A}&n=Alex`],
  ['v=2 without keys', `linkup://pair?v=2&id=${A}&n=Alex`],
  ['uppercase id', `linkup://pair?v=1&id=${A.toUpperCase()}&n=Alex`],
  ['short id', 'linkup://pair?v=1&id=a1a1&n=Alex'],
  ['counterfeit id', 'linkup://pair?v=1&id=zzzzzzzzzzzzzzzz&n=Alex'],
  ['reserved zero id', 'linkup://pair?v=1&id=0000000000000000&n=Alex'],
  ['missing id', 'linkup://pair?v=1&n=Alex'],
  ['missing n', `linkup://pair?v=1&id=${A}`],
  ['empty n', `linkup://pair?v=1&id=${A}&n=`],
  ['truncated escape', `linkup://pair?v=1&id=${A}&n=Alex%2`],
  ['bare percent', `linkup://pair?v=1&id=${A}&n=100%`],
  ['invalid UTF-8', `linkup://pair?v=1&id=${A}&n=%C0%AF`],
  ['raw & in n', `linkup://pair?v=1&id=${A}&n=A&B`],
  ['encoded newline in name', pairV2('n=Alex%0ABob')],
  ['v2 canonical', pairV2('n=Alex%21')],
  ['v2 padded pk', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64}%3D%3D&ik=${ED25519_B64}&t=${TOKEN_B64}`],
  ['v2 non-canonical pk', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64.slice(0, 42)}F&ik=${ED25519_B64}&t=${TOKEN_B64}`],
  ['v2 missing ik', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64}&t=${TOKEN_B64}`],
  ['v2 missing t', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64}&ik=${ED25519_B64}`],
  ['v2 short t', `linkup://pair?v=2&id=${A}&n=Alex&pk=${X25519_B64}&ik=${ED25519_B64}&t=${TOKEN_B64.slice(0, 21)}`],
  ['v2 raw space in n', `linkup://pair?v=2&id=${A}&n=Alex Doe&pk=${X25519_B64}&ik=${ED25519_B64}&t=${TOKEN_B64}`],
  ['org canonical', `linkup://org?v=1&kid=1&pk=${PK}&l=Main%20Stage`],
  ['org v=2 rejected', `linkup://org?v=2&kid=1&pk=${PK}&l=Ops`],
  ['org kid=007', `linkup://org?v=1&kid=007&pk=${PK}&l=Ops`],
  ['org kid=256', `linkup://org?v=1&kid=256&pk=${PK}&l=Ops`],
  ['org uppercase pk', `linkup://org?v=1&kid=1&pk=${PK.toUpperCase()}&l=Ops`],
  ['org missing l', `linkup://org?v=1&kid=1&pk=${PK}`],
];

test('Parity: iOS and Android agree on all 54 codec verdicts', async (t) => {
  for (const [name, uri] of PARITY_VECTORS) {
    await t.test(name, () => {
      let i;
      try {
        i = { ok: true, payload: ios.decodeURI(uri) };
      } catch (error) {
        i = { ok: false, payload: null, message: ios.describeQRError(error) };
      }
      const a = android.parse(uri);
      assert.equal(
        i.ok, a.ok,
        `${name}: iOS ${i.ok ? 'ACCEPT' : 'REJECT'} vs Android ${a.ok ? 'ACCEPT' : 'REJECT'}\n` +
        `  iOS: ${i.ok ? 'accept' : i.message}\n  And: ${a.ok ? 'accept' : a.message}`,
      );
      if (!i.ok || !a.ok) return;
      if (i.payload.kind === 'org' || i.payload.kind === 'pair' || i.payload.kind === 'pairV2') {
        assert.equal(ios.hexString(i.payload.userId ?? i.payload.publicKey),
          android.toHex(a.payload.userId ?? a.payload.publicKey), `${name}: ids`);
        if (i.payload.displayName !== undefined) {
          assert.equal(i.payload.displayName, a.payload.displayName, `${name}: display name`);
        }
        if (i.payload.kind === 'pairV2') {
          assert.deepEqual(i.payload.token, a.payload.token, `${name}: token`);
          assert.deepEqual(i.payload.x25519PublicKey, a.payload.x25519PublicKey, `${name}: pk`);
          assert.deepEqual(i.payload.ed25519PublicKey, a.payload.ed25519PublicKey, `${name}: ik`);
        }
      }
    });
  }
});

test('Parity: both apps refuse their OWN QR with the same words', () => {
  const ownV1 = pair('n=Me');
  const ownV2 = pairV2('n=Me');
  for (const raw of [ownV1, ownV2]) {
    const i = ios.handleScannedQRURI(raw, A);
    const a = android.importQrUri(raw, A);
    assert.equal(i.ok, false);
    assert.equal(a.ok, false);
    assert.equal(i.message, "That's your own LinkUp QR code.");
    assert.equal(a.message, "That's your own LinkUp QR code.");
  }
});

test('Parity: both apps refuse a keyless v1 QR from a friend', () => {
  const i = ios.handleScannedQRURI(pair('n=Alex'), C);
  const a = android.importQrUri(pair('n=Alex'), C);
  assert.equal(i.message, 'Ask your friend to update LinkUp.');
  assert.equal(a.message, 'Ask your friend to update LinkUp.');
});

// ===========================================================================
// Pins — surviving divergences (open findings; expected to fail when fixed)
// ===========================================================================

test('Pin P1 (F-06): blank display name — iOS accepts, Android rejects', () => {
  const i = ios.decodeURI(pair('n=%20%20'));
  assert.equal(i.displayName, '  ', 'F-06 fixed? update the finding and this pin');
  assert.equal(android.parse(pair('n=%20%20')).ok, false);
});

test('Pin P1b (F-06): ideographic space name — iOS accepts, Android rejects', () => {
  assert.equal(ios.decodeURI(pair('n=%E3%80%80')).displayName, '\u3000');
  assert.equal(android.parse(pair('n=%E3%80%80')).ok, false);
});

test('Pin P2 (F-07): raw astral char in n — iOS keeps it, Android corrupts to "??"', () => {
  assert.equal(ios.decodeURI(`linkup://pair?v=1&id=${A}&n=${EMOJI}`).displayName, EMOJI);
  assert.equal(android.parse(`linkup://pair?v=1&id=${A}&n=${EMOJI}`).payload.displayName, '??',
    'F-07 fixed? update the finding and this pin');
});

test('Pin P3 (F-08): organizer kid="+5" / "-0" — iOS rejects, Android accepts', () => {
  assert.throws(() => ios.decodeURI(`linkup://org?v=1&kid=+5&pk=${PK}&l=Ops`));
  assert.equal(android.parse(`linkup://org?v=1&kid=+5&pk=${PK}&l=Ops`).payload.keyId, 5);
  assert.throws(() => ios.decodeURI(`linkup://org?v=1&kid=-0&pk=${PK}&l=Ops`));
  assert.equal(android.parse(`linkup://org?v=1&kid=-0&pk=${PK}&l=Ops`).payload.keyId, 0);
});

test('Pin P4 (F-09): encode trim — iOS keeps surrounding spaces, Android trims', () => {
  assert.equal(ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Alex ' }),
    `linkup://pair?v=1&id=${A}&n=Alex%20`);
  assert.equal(android.encodeFriendPair(A_BYTES, 'Alex '), `linkup://pair?v=1&id=${A}&n=Alex`);
});

test('Pin P5 (NEW N-01): a raw TAB inside n — iOS accepts, Android rejects any whitespace', () => {
  const rawTab = `linkup://pair?v=1&id=${A}&n=Alex\tBob`;
  assert.equal(ios.decodeURI(rawTab).displayName, 'Alex\tBob',
    'N-01 fixed? iOS now rejects all raw whitespace — update the finding');
  assert.equal(android.parse(rawTab).ok, false);
});

test('Guard P8 (N-02, corrected R3): a raw SPACE in the organizer label — both refuse', () => {
  const uri = `linkup://org?v=1&kid=1&pk=${PK}&l=Main Stage`;
  // IdentityCodec.swift:360-364 carries the same raw '+' / U+0020 guard on the org branch as on
  // `n`. R2 @5fcbfce omitted it from the transcription and mis-reported B-08/B-09 as open.
  assert.throws(() => ios.decodeURI(uri), (e) => e.detail === 'l',
    'N-02 regressed? iOS now accepts a raw space in l — re-measure §8.3');
  assert.equal(android.parse(uri).ok, false);
});

test('Pin P8b (N-02, corrected R3): a raw TAB in the organizer label — iOS accepts, Android rejects any whitespace', () => {
  const uri = `linkup://org?v=1&kid=1&pk=${PK}&l=Main\tStage`;
  assert.equal(ios.decodeURI(uri).label, 'Main\tStage',
    'N-02 fixed? iOS now refuses all raw whitespace in l — update the finding');
  assert.equal(android.parse(uri).ok, false);
});

test('Pin P6 (N-02b): blank organizer label — iOS accepts, Android rejects', () => {
  assert.equal(ios.decodeURI(`linkup://org?v=1&kid=1&pk=${PK}&l=%20`).label, ' ');
  assert.equal(android.parse(`linkup://org?v=1&kid=1&pk=${PK}&l=%20`).ok, false);
});

test('Pin P7 (NEW N-03): v2 payload key order — iOS emits pk,ik,t; Android emits the same, but neither contract pins it', () => {
  const userId = A_BYTES;
  const xpk = Uint8Array.from({ length: 32 }, () => 0x11);
  const ik = Uint8Array.from({ length: 32 }, () => 0x22);
  const token = Uint8Array.from({ length: 16 }, () => 0x33);
  const iosUri = ios.encodeURI({
    kind: 'pairV2', userId, displayName: 'Alex!',
    x25519PublicKey: xpk, ed25519PublicKey: ik, token,
  });
  const androidUri = android.encodeFriendPairV2(userId, 'Alex!', xpk, ik, token);
  assert.equal(iosUri, androidUri);
  // Documented here because SPEC §8.1 does not specify parameter order and both codecs
  // accept any order: a third implementation may differ without breaking scanning.
  assert.ok(iosUri.includes('&pk=') && iosUri.includes('&ik=') && iosUri.includes('&t='));
});

// ===========================================================================
// Shared golden vectors — fixtures/qr-v1.json (replayed by both codecs and by
// ios/LinkUpTests/QRPairingAuditTests.swift in CI)
// ===========================================================================

const QR_FIXTURES = JSON.parse(readFileSync(join(REPO, 'fixtures', 'qr-v1.json'), 'utf8'));

function iosReason(error) {
  switch (error.kind) {
    case 'invalidURI': return 'invalid_uri';
    case 'unsupportedScheme': return 'unsupported_scheme';
    case 'unsupportedHost': return 'unknown_host';
    case 'unsupportedVersion': return 'unsupported_version';
    case 'missingParameter': return 'missing_parameter';
    case 'invalidParameter':
      return { id: 'invalid_id', n: 'invalid_name', kid: 'invalid_key_id', pk: 'invalid_public_key', t: 'invalid_token', l: 'invalid_label' }[error.detail];
    default: return `unmapped(${error.kind})`;
  }
}

function androidReason(message) {
  if (/Unsupported URI scheme/.test(message)) return 'unsupported_scheme';
  if (/Missing query parameters|Malformed query parameters/.test(message)) return 'invalid_uri';
  if (/Missing version parameter|Missing '(id|n|kid|pk|ik|l)'|Missing '(pk|ik|t)' in v=2/.test(message)) return 'missing_parameter';
  if (/Unsupported QR version/.test(message)) return 'unsupported_version';
  if (/Unknown linkup host/.test(message)) return 'unknown_host';
  if (/Invalid 'id'|Reserved user_id/.test(message)) return 'invalid_id';
  if (/Invalid percent-encoding in 'n'|Display name|Raw '\+' or whitespace not allowed in 'n'/.test(message)) return 'invalid_name';
  if (/Invalid 'kid'/.test(message)) return 'invalid_key_id';
  if (/Invalid 'pk' \(expected 64/.test(message)) return 'invalid_public_key';
  if (/Invalid 'pk' \(expected 43/.test(message)) return 'invalid_public_key';
  if (/Invalid 'ik'/.test(message)) return 'invalid_ed25519_key';
  if (/Invalid 't'/.test(message)) return 'invalid_token';
  if (/Invalid percent-encoding in 'l'|Organizer label|Raw '\+' or whitespace not allowed in 'l'/.test(message)) return 'invalid_label';
  return `unmapped(${message})`;
}

test('Fixture contract: every fixtures/qr-v1.json decode vector holds on both platforms', async (t) => {
  assert.ok(QR_FIXTURES.decode.length >= 40, 'fixture set shrank unexpectedly');
  for (const vector of QR_FIXTURES.decode) {
    await t.test(vector.id, () => {
      const want = vector.expected;
      // Both real call sites trim the surrounding whitespace/newlines before decoding
      // (iOS AppState.swift:3122 in handleScannedQRURI; Android QrPayloadCodec.kt:38 in parse),
      // so the harness trims too and the fixture asserts payload semantics, not caller hygiene.
      const uri = vector.uri.trim();
      let i;
      try {
        i = { ok: true, payload: ios.decodeURI(uri) };
      } catch (error) {
        i = { ok: false, payload: null, reason: iosReason(error) };
      }
      const a = android.parse(uri);

      assert.equal(i.ok, want.ok, `iOS: expected ok=${want.ok}, got ${i.ok ? 'ok' : i.reason}`);
      assert.equal(a.ok, want.ok, `Android: expected ok=${want.ok}, got ${a.ok ? 'ok' : a.message}`);
      if (!want.ok) {
        assert.equal(i.reason, want.reason, `iOS reason for ${vector.id}`);
        assert.equal(androidReason(a.message), want.reason, `Android reason for ${vector.id}`);
        return;
      }
      if (want.kind === 'pair' || want.kind === 'pairV2') {
        assert.equal(ios.hexString(i.payload.userId), want.user_id_hex, `${vector.id} iOS id`);
        assert.equal(android.toHex(a.payload.userId), want.user_id_hex, `${vector.id} Android id`);
        assert.equal(i.payload.displayName, want.display_name, `${vector.id} iOS name`);
        assert.equal(a.payload.displayName, want.display_name, `${vector.id} Android name`);
        if (want.kind === 'pairV2') {
          assert.equal(ios.hexString(i.payload.x25519PublicKey), want.x25519_public_hex, `${vector.id} iOS pk`);
          assert.equal(ios.hexString(i.payload.ed25519PublicKey), want.ed25519_public_hex, `${vector.id} iOS ik`);
          assert.equal(ios.hexString(i.payload.token), want.token_hex, `${vector.id} iOS t`);
          assert.equal(android.toHex(a.payload.token), want.token_hex, `${vector.id} Android t`);
        }
      } else {
        assert.equal(i.payload.keyId, want.key_id);
        assert.equal(a.payload.keyId, want.key_id);
        assert.equal(i.payload.label, want.label);
        assert.equal(a.payload.label, want.label);
      }
    });
  }
});

test('Fixture contract: every fixtures/qr-v1.json encode vector holds on both platforms', async (t) => {
  for (const vector of QR_FIXTURES.encode) {
    await t.test(vector.id, () => {
      const userId = ios.dataFromHexString(vector.user_id_hex);
      if (vector.label !== undefined) {
        const pkBytes = ios.dataFromHexString(vector.public_key_hex);
        const payload = { kind: 'org', keyId: vector.key_id, publicKey: pkBytes, label: vector.label };
        assert.equal(ios.encodeURI(payload), vector.expected_uri, 'iOS org encode');
        assert.equal(android.encodeOrgKey(vector.key_id, pkBytes, vector.label), vector.expected_uri, 'Android org encode');
        return;
      }
      if (vector.qr_token_hex !== undefined) {
        const xpk = ios.dataFromHexString(vector.x25519_public_hex);
        const ik = ios.dataFromHexString(vector.ed25519_public_hex);
        const token = ios.dataFromHexString(vector.qr_token_hex);
        const payload = {
          kind: 'pairV2', userId, displayName: vector.display_name,
          x25519PublicKey: xpk, ed25519PublicKey: ik, token,
        };
        assert.equal(ios.encodeURI(payload), vector.expected_uri, 'iOS v2 encode');
        assert.equal(android.encodeFriendPairV2(userId, vector.display_name, xpk, ik, token),
          vector.expected_uri, 'Android v2 encode');
        return;
      }
      const payload = { kind: 'pair', userId, displayName: vector.display_name };
      assert.equal(ios.encodeURI(payload), vector.expected_uri, 'iOS v1 encode');
      assert.equal(android.encodeFriendPair(userId, vector.display_name), vector.expected_uri, 'Android v1 encode');
    });
  }
});

// ===========================================================================
// Guards — source-level facts behind docs/ops/QR-PAIRING-AUDIT-IOS.md §8
// =============================================================================

function walkSwift(dir) {
  const out = [];
  for (const entry of readdirSync(dir)) {
    const path = join(dir, entry);
    if (statSync(path).isDirectory()) out.push(...walkSwift(path));
    else if (entry.endsWith('.swift')) out.push(path);
  }
  return out;
}

const read = (rel) => readFileSync(join(REPO, rel), 'utf8');

test('Guard F-01 (FIXED at e990254): iOS now HAS a camera QR scanner', () => {
  const scanner = read('ios/LinkUp/Views/QRScannerView.swift');
  assert.match(scanner, /AVCaptureSession/, 'scanner disappeared: F-01 regressed, update §8');
  assert.match(scanner, /handleScannedQRURI/, 'scanner must delegate parsing to AppState');
  assert.match(read('ios/project.yml'), /NSCameraUsageDescription/);
});

test('Guard F-03 (FIXED): own QR is refused with a visible message on both platforms', () => {
  const appState = read('ios/LinkUp/AppState.swift');
  assert.match(appState, /That's your own LinkUp QR code\./, 'own-QR refusal disappeared');
  assert.match(read('android/app/src/main/java/org/linkup/app/ui/ReleaseWording.kt'),
    /OWN_QR_CODE/, 'Android own-QR wording disappeared');
});

test('Guard F-06 (OPEN): iOS still lacks a blank-name check that Android has', () => {
  const iosCodec = read('ios/LinkUp/Protocol/IdentityCodec.swift');
  assert.ok(!/isBlank\(/.test(iosCodec));
  assert.match(iosCodec, /!decodedName\.isEmpty/);
  assert.match(read('android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt'), /isBlank\(\)/);
});

test('Guard F-02 (OPEN): messages from an unpaired sender still have no conversation row', () => {
  const conversationList = read('ios/LinkUp/Models/ConversationList.swift');
  // rows are derived only from paired friends
  assert.match(conversationList, /sortedFriends: \[PairedFriend\]/);
  assert.ok(!/unpaired|unknownSender|stranger/i.test(conversationList),
    'an unpaired-sender surface appeared: F-02 may be fixed, update §8');
  const messagesView = read('ios/LinkUp/Views/MessagesView.swift');
  assert.match(messagesView, /ForEach\(appState\.conversationRows\)/);
});

test('Guard F-12 (FIXED): a paired friend can be removed', () => {
  assert.match(read('ios/LinkUp/AppState.swift'), /func removeFriend\(/);
  assert.match(read('ios/LinkUp/Views/MessagesView.swift'), /swipeActions/);
});

test('Guard R2: both platforms emit and accept pair v=2 (fixtures stay relevant)', () => {
  assert.match(read('ios/LinkUp/Protocol/IdentityCodec.swift'), /linkup:\/\/pair\?v=2/);
  assert.match(read('android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt'), /pair\?v=2/);
  for (const rel of ['ios/LinkUp/Protocol/IdentityCodec.swift',
    'android/app/src/main/java/org/linkup/app/protocol/QrPayloadCodec.kt']) {
    assert.match(read(rel), /v=1/, `${rel}: v1 must stay accepted for one release cycle`);
  }
});
