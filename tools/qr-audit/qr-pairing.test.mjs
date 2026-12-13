// Pure, device-free tests for the LinkUp §8 QR pairing payload.
//
//   node --test tools/qr-audit/qr-pairing.test.mjs
//
// Scope: the string <-> payload codec on both platforms, and the source-level facts
// this audit depends on. No UI, no camera, no phone, no Gradle, no Xcode.
//
// How to read the naming:
//   * Fidelity  — the transcription reproduces expectations that are ALREADY committed
//                 in the Swift/Kotlin test suites, so any divergence reported further
//                 down is real code divergence and not a transcription bug.
//   * Contract  — SPEC §8 requirements. These must pass before and after the fix.
//   * Parity    — SPEC §8 behaviours both platforms must share.
//   * Pin       — documents TODAY's behaviour, including the parts this audit calls
//                 bugs. A Pin test is expected to FAIL (deliberately) once the matching
//                 finding in docs/ops/QR-PAIRING-AUDIT-IOS.md is fixed: update the
//                 expectation and the finding status together.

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
const C = 'c3c3c3c3c3c3c3c3'; // SPEC §9 identity C
const PK = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a'; // SPEC §7.2 test key 1
const EMOJI = '\u{1F3B5}';

const pair = (q) => `linkup://pair?v=1&id=${A}&${q}`;

// ===========================================================================
// Fidelity — iOS transcription vs already-committed Swift expectations
// ios/LinkUpTests/BLEFixturesTests.swift:126-150 testQRPayloadRFC3986AndVersionRejection
// ===========================================================================

test('Fidelity/iOS: encode + decode round-trip matches BLEFixturesTests.swift:128-136', () => {
  const uri = ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Alex!' });
  assert.equal(uri, 'linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21');
  assert.deepEqual(ios.decodeURI(uri), {
    kind: 'pair',
    userId: A_BYTES,
    displayName: 'Alex!',
  });

  const spaceUri = ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Main Stage' });
  assert.ok(spaceUri.includes('Main%20Stage'));
  assert.ok(!spaceUri.includes('+'));
  assert.equal(ios.decodeURI(spaceUri).displayName, 'Main Stage');
});

test('Fidelity/iOS: organizer round-trip matches BLEFixturesTests.swift:140-143', () => {
  const pkBytes = ios.dataFromHexString(PK);
  const uri = ios.encodeURI({ kind: 'org', keyId: 1, publicKey: pkBytes, label: 'Stage Ops' });
  assert.ok(uri.includes('Stage%20Ops'));
  const decoded = ios.decodeURI(uri);
  assert.equal(decoded.kind, 'org');
  assert.equal(decoded.keyId, 1);
  assert.equal(decoded.label, 'Stage Ops');
  assert.equal(ios.hexString(decoded.publicKey), PK);
});

test('Fidelity/iOS: v=2 throws unsupportedVersion("2") per BLEFixturesTests.swift:145-150', () => {
  assert.throws(
    () => ios.decodeURI('linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=Alex'),
    (error) => error instanceof ios.QRPayloadError &&
      error.kind === 'unsupportedVersion' && error.detail === '2',
  );
});

// ===========================================================================
// Fidelity — Android transcription vs already-committed Kotlin expectations
// ProtocolEdgeCasesTest.kt:205-225 and :450-457, StrictnessAndWidgetStoreTest.kt:60-67
// ===========================================================================

test('Fidelity/Android: encodeFriendPair matches ProtocolEdgeCasesTest.kt:210', () => {
  assert.equal(
    android.encodeFriendPair(A_BYTES, 'Alex Smith!'),
    'linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Smith%21',
  );
});

test('Fidelity/Android: encodeOrgKey matches ProtocolEdgeCasesTest.kt:217', () => {
  const pkBytes = Uint8Array.from(
    PK.match(/../g).map((h) => parseInt(h, 16)),
  );
  assert.equal(
    android.encodeOrgKey(1, pkBytes, 'Main Org'),
    `linkup://org?v=1&kid=1&pk=${PK}&l=Main%20Org`,
  );
});

test('Fidelity/Android: v=2 is a QrParseResult.Error per ProtocolEdgeCasesTest.kt:221', () => {
  const result = android.parse('linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=Alex');
  assert.equal(result.ok, false);
  assert.match(result.message, /Unsupported QR version/);
});

test('Fidelity/Android: "+" stays literal per ProtocolEdgeCasesTest.kt:454', () => {
  const result = android.parse('linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=A+B');
  assert.equal(result.ok, true);
  assert.equal(result.payload.displayName, 'A+B');
});

test('Fidelity/Android: uppercase id rejected per ProtocolEdgeCasesTest.kt:456', () => {
  assert.equal(android.parse('linkup://pair?v=1&id=B2B2B2B2B2B2B2B2&n=Bob').ok, false);
});

test('Fidelity/Android: blank names rejected per StrictnessAndWidgetStoreTest.kt:63-66', () => {
  assert.equal(android.parse(pair('n=')).ok, false);
  assert.equal(android.parse(pair('n=%20%20')).ok, false);
  assert.equal(android.parse(`linkup://org?v=1&kid=1&pk=${PK}&l=`).ok, false);
  assert.equal(android.parse(`linkup://org?v=1&kid=1&pk=${PK}&l=%20`).ok, false);
});

// ===========================================================================
// Contract — SPEC §8.1/§8.2, must hold before and after the pairing fix
// ===========================================================================

test('Contract/iOS: %20 encodes space, never "+" (SPEC §8 line 1)', () => {
  const uri = ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Alex Doe!' });
  assert.equal(uri, `linkup://pair?v=1&id=${A}&n=Alex%20Doe%21`);
});

test('Contract/iOS: lowercase 16-char hex user_id is required, both directions', () => {
  assert.match(ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'x' }), /id=a1a1a1a1a1a1a1a1&/);
  for (const bad of ['A1A1A1A1A1A1A1A1', 'a1a1', 'zzzzzzzzzzzzzzzz', '0000000000000000', 'ffffffffffffffff']) {
    assert.throws(
      () => ios.decodeURI(`linkup://pair?v=1&id=${bad}&n=Alex`),
      (e) => e.kind === 'invalidParameter' && e.detail === 'id',
      `iOS accepted bad id ${bad}`,
    );
  }
});

test('Contract/iOS: only v=1 is accepted and unknown versions are user-visible', () => {
  for (const v of ['2', '01', '1.0', '', 'ONE']) {
    assert.throws(
      () => ios.decodeURI(`linkup://pair?v=${v}&id=${A}&n=Alex`),
      (e) => e.kind === 'unsupportedVersion',
    );
  }
  assert.equal(
    ios.describeQRError(new ios.QRPayloadError('unsupportedVersion', '2')),
    'Unsupported QR version v=2. Only v=1 is supported.',
  );
});

test('Contract/iOS: 32-byte display-name cap is enforced on decode and on encode', () => {
  assert.equal(ios.decodeURI(pair(`n=${'x'.repeat(32)}`)).displayName.length, 32);
  assert.throws(() => ios.decodeURI(pair(`n=${'x'.repeat(33)}`)), (e) => e.detail === 'n');
  assert.equal(ios.truncateDisplayName('x'.repeat(40)).length, 32);
  // 9 x 4-byte emoji = 36 bytes -> cut to 8 whole scalars
  assert.equal(ios.truncateDisplayName(EMOJI.repeat(9)), EMOJI.repeat(8));
});

test('Contract/iOS: padded / newline-wrapped URIs from a paste still parse (AppState.swift:432)', () => {
  const padded = `  \n\t ${pair('n=Alex%21')} \n\n`;
  assert.equal(ios.handleURIString(padded).payload.displayName, 'Alex!');
});

test('Contract/iOS: malformed payloads never throw out of the app-level entry point', () => {
  const hostile = [
    '',
    'linkup',
    'linkup://',
    'linkup://pair',
    'linkup://pair?',
    `${pair('n=Alex&')}`,
    `${pair('n=Alex%2')}`,
    `${pair('n=%C0%AF')}`,
    `${pair('n=A&B')}`,
  ];
  for (const raw of hostile) {
    const result = ios.handleURIString(raw);
    assert.equal(result.ok, false, `expected rejection of ${JSON.stringify(raw)}`);
    assert.equal(typeof ios.describeQRError(result.error), 'string');
  }
});

test('Contract/Android: same malformed set is rejected without throwing', () => {
  const hostile = [
    '',
    'linkup',
    'linkup://',
    'linkup://pair',
    'linkup://pair?',
    `${pair('n=Alex&')}`,
    `${pair('n=Alex%2')}`,
    `${pair('n=%C0%AF')}`,
    `${pair('n=A&B')}`,
  ];
  for (const raw of hostile) {
    const result = android.parse(raw);
    assert.equal(result.ok, false, `expected rejection of ${JSON.stringify(raw)}`);
    assert.equal(typeof result.message, 'string');
  }
});

// ===========================================================================
// Parity — SPEC §8 says the payload is one shared contract. Where the two
// transcriptions agree, pin the agreement so a future edit to one side only
// shows up as a failing test rather than a field-report.
// ===========================================================================

const PARITY_VECTORS = [
  ['canonical', `linkup://pair?v=1&id=${A}&n=Alex%21`],
  ['%20 space', `linkup://pair?v=1&id=${A}&n=Alex%20Doe%21`],
  ['multi-byte percent-encoded', `linkup://pair?v=1&id=${A}&n=Ana%20%C8%98tefan`],
  ['raw BMP non-ASCII', `linkup://pair?v=1&id=${A}&n=Ana Ștefan`],
  ['literal percent', `linkup://pair?v=1&id=${A}&n=100%25`],
  ['encoded equals in name', `linkup://pair?v=1&id=${A}&n=A%3DB`],
  ['extra parameter ignored', `linkup://pair?v=1&id=${A}&n=Alex&extra=1`],
  ['duplicate n, last wins', `linkup://pair?v=1&id=${A}&n=First&n=Second`],
  ['32-byte name', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(32)}`],
  ['33-byte name rejected', `linkup://pair?v=1&id=${A}&n=${'x'.repeat(33)}`],
  ['8 emoji (32 bytes)', `linkup://pair?v=1&id=${A}&n=${encodeURIComponent(EMOJI.repeat(8))}`],
  ['trailing slash on host', `linkup://pair/?v=1&id=${A}&n=Alex`],
  ['no query', 'linkup://pair'],
  ['empty query', 'linkup://pair?'],
  ['trailing &', `linkup://pair?v=1&id=${A}&n=Alex&`],
  ['field without =', `linkup://pair?v=1&id=${A}&n=Alex&junk`],
  ['uppercase scheme', `LINKUP://pair?v=1&id=${A}&n=Alex`],
  ['single slash', `linkup:/pair?v=1&id=${A}&n=Alex`],
  ['unknown host', `linkup://friend?v=1&id=${A}&n=Alex`],
  ['nested :// in name', `linkup://pair?v=1&id=${A}&n=http://x`],
  ['v=2', `linkup://pair?v=2&id=${A}&n=Alex`],
  ['v=01', `linkup://pair?v=01&id=${A}&n=Alex`],
  ['v missing', `linkup://pair?id=${A}&n=Alex`],
  ['V=1 uppercase key', `linkup://pair?V=1&id=${A}&n=Alex`],
  ['v duplicated, last bad', `linkup://pair?v=1&v=2&id=${A}&n=Alex`],
  ['uppercase id', `linkup://pair?v=1&id=${A.toUpperCase()}&n=Alex`],
  ['short id', 'linkup://pair?v=1&id=a1a1&n=Alex'],
  ['counterfeit id', 'linkup://pair?v=1&id=zzzzzzzzzzzzzzzz&n=Alex'],
  ['missing id', 'linkup://pair?v=1&n=Alex'],
  ['missing n', `linkup://pair?v=1&id=${A}`],
  ['empty n', `linkup://pair?v=1&id=${A}&n=`],
  ['truncated escape', `linkup://pair?v=1&id=${A}&n=Alex%2`],
  ['bare percent', `linkup://pair?v=1&id=${A}&n=100%`],
  ['invalid UTF-8', `linkup://pair?v=1&id=${A}&n=%C0%AF`],
  ['raw & in n', `linkup://pair?v=1&id=${A}&n=A&B`],
  ['plus instead of %20', `linkup://pair?v=1&id=${A}&n=Alex+Doe`],
  ['encoded newline in name', `linkup://pair?v=1&id=${A}&n=Alex%0ABob`],
  ['org canonical', `linkup://org?v=1&kid=1&pk=${PK}&l=Main%20Stage`],
  ['org kid=007', `linkup://org?v=1&kid=007&pk=${PK}&l=Ops`],
  ['org kid=256', `linkup://org?v=1&kid=256&pk=${PK}&l=Ops`],
  ['org uppercase pk', `linkup://org?v=1&kid=1&pk=${PK.toUpperCase()}&l=Ops`],
  ['org missing l', `linkup://org?v=1&kid=1&pk=${PK}`],
];

test('Parity: iOS and Android accept/reject the same 42 payloads identically', async (t) => {
  for (const [name, uri] of PARITY_VECTORS) {
    await t.test(name, () => {
      const i = ios.handleURIString(uri);
      const a = android.parse(uri);
      assert.equal(
        i.ok, a.ok,
        `${name}: iOS ${i.ok ? 'ACCEPT' : 'REJECT'} vs Android ${a.ok ? 'ACCEPT' : 'REJECT'}\n` +
        `  iOS: ${i.ok ? 'accept' : ios.describeQRError(i.error)}\n` +
        `  And: ${a.ok ? 'accept' : a.message}`,
      );
      if (i.ok && a.ok) {
        if (i.payload.kind === 'pair') {
          assert.equal(ios.hexString(i.payload.userId), ios.hexString(a.payload.userId), `${name}: user_id`);
          assert.equal(i.payload.displayName, a.payload.displayName, `${name}: display name`);
        } else {
          assert.equal(i.payload.keyId, a.payload.keyId, `${name}: key_id`);
          assert.equal(i.payload.label, a.payload.label, `${name}: label`);
        }
      }
    });
  }
});

// ===========================================================================
// Pin — today's known divergences. Each maps to a finding in
// docs/ops/QR-PAIRING-AUDIT-IOS.md. These tests PASS today and are expected to
// fail once the corresponding finding is fixed: that failure is the signal to
// update both the test and the finding.
// ===========================================================================

test('Pin D1 (finding F-06): iOS accepts a whitespace-only display name, Android rejects it', () => {
  const i = ios.handleURIString(pair('n=%20%20'));
  const a = android.parse(pair('n=%20%20'));
  assert.equal(i.ok, true, 'iOS behaviour changed: it now rejects a blank name — good, update F-06');
  assert.equal(i.payload.displayName, '  ');
  assert.equal(a.ok, false, 'Android behaviour changed: update F-06');
});

test('Pin D2 (finding F-07): a raw astral character in n= is preserved by iOS, corrupted to "??" by Android', () => {
  const i = ios.handleURIString(pair(`n=${EMOJI}`));
  const a = android.parse(pair(`n=${EMOJI}`));
  assert.equal(i.payload.displayName, EMOJI);
  assert.equal(a.payload.displayName, '??', 'Android per-code-unit re-encoding changed: update F-07');
});

test('Pin D3 (finding F-08): organizer kid="+5" and kid="-0" are rejected by iOS, accepted by Android', () => {
  assert.equal(ios.handleURIString(`linkup://org?v=1&kid=+5&pk=${PK}&l=Ops`).ok, false);
  assert.equal(android.parse(`linkup://org?v=1&kid=+5&pk=${PK}&l=Ops`).payload.keyId, 5);
  assert.equal(ios.handleURIString(`linkup://org?v=1&kid=-0&pk=${PK}&l=Ops`).ok, false);
  assert.equal(android.parse(`linkup://org?v=1&kid=-0&pk=${PK}&l=Ops`).payload.keyId, 0);
});

test('Pin D4 (finding F-09): encodeURI does not trim the name, Android encodeFriendPair does', () => {
  assert.equal(
    ios.encodeURI({ kind: 'pair', userId: A_BYTES, displayName: 'Alex ' }),
    `linkup://pair?v=1&id=${A}&n=Alex%20`,
  );
  assert.equal(android.encodeFriendPair(A_BYTES, 'Alex '), `linkup://pair?v=1&id=${A}&n=Alex`);
});

test('Pin D5 (finding F-10): both platforms accept a self-pair payload (id == own id)', () => {
  assert.equal(ios.handleURIString(`linkup://pair?v=1&id=${C}&n=Me`).ok, true);
  assert.equal(android.parse(`linkup://pair?v=1&id=${C}&n=Me`).ok, true);
});

test('Pin D6 (finding F-11): a "+" that should have been %20 is accepted as a literal plus by both', () => {
  const i = ios.handleURIString(pair('n=Alex+Doe'));
  const a = android.parse(pair('n=Alex+Doe'));
  assert.equal(i.payload.displayName, 'Alex+Doe');
  assert.equal(a.payload.displayName, 'Alex+Doe');
});

// ===========================================================================
// Shared golden vectors — fixtures/qr-v1.json
//
// The declarations in that file are hand-written, so this is the cross-platform
// contract check: both transcriptions are compared against the same expected
// values. It is the QR analogue of fixtures/ble-v1.json for frames, and it did
// not exist before this audit.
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
      return { id: 'invalid_id', n: 'invalid_name', kid: 'invalid_key_id', pk: 'invalid_public_key', l: 'invalid_label' }[error.detail];
    default: return `unmapped(${error.kind})`;
  }
}

function androidReason(message) {
  if (/Unsupported URI scheme/.test(message)) return 'unsupported_scheme';
  if (/Missing query parameters|Malformed query parameters/.test(message)) return 'invalid_uri';
  if (/Missing version parameter|Missing '(id|n|kid|pk|l)'/.test(message)) return 'missing_parameter';
  if (/Unsupported QR version/.test(message)) return 'unsupported_version';
  if (/Unknown linkup host/.test(message)) return 'unknown_host';
  if (/Invalid 'id'|Reserved user_id/.test(message)) return 'invalid_id';
  if (/Invalid percent-encoding in 'n'|Display name/.test(message)) return 'invalid_name';
  if (/Invalid 'kid'/.test(message)) return 'invalid_key_id';
  if (/Invalid 'pk'/.test(message)) return 'invalid_public_key';
  if (/Invalid percent-encoding in 'l'|Organizer label/.test(message)) return 'invalid_label';
  return `unmapped(${message})`;
}

test('Fixture contract: every fixtures/qr-v1.json decode vector holds on both platforms', async (t) => {
  assert.ok(QR_FIXTURES.decode.length >= 25, 'fixture set shrank unexpectedly');
  for (const vector of QR_FIXTURES.decode) {
    await t.test(vector.id, () => {
      const want = vector.expected;
      const i = ios.handleURIString(vector.uri);
      const a = android.parse(vector.uri);

      assert.equal(i.ok, want.ok, `iOS: expected ok=${want.ok}, got ${i.ok ? 'ok' : ios.describeQRError(i.error)}`);
      assert.equal(a.ok, want.ok, `Android: expected ok=${want.ok}, got ${a.ok ? 'ok' : a.message}`);

      if (!want.ok) {
        assert.equal(iosReason(i.error), want.reason, `iOS reason for ${vector.id}`);
        assert.equal(androidReason(a.message), want.reason, `Android reason for ${vector.id}`);
        return;
      }
      if (want.kind === 'pair') {
        assert.equal(ios.hexString(i.payload.userId), want.user_id_hex);
        assert.equal(ios.hexString(a.payload.userId), want.user_id_hex);
        assert.equal(i.payload.displayName, want.display_name);
        assert.equal(a.payload.displayName, want.display_name);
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
      if (vector.label !== undefined) {
        const pkBytes = ios.dataFromHexString(vector.public_key_hex);
        assert.equal(
          ios.encodeURI({ kind: 'org', keyId: vector.key_id, publicKey: pkBytes, label: vector.label }),
          vector.expected_uri,
          'iOS org encode',
        );
        assert.equal(
          android.encodeOrgKey(vector.key_id, pkBytes, vector.label),
          vector.expected_uri,
          'Android org encode',
        );
        return;
      }
      const userId = ios.dataFromHexString(vector.user_id_hex);
      assert.equal(
        ios.encodeURI({ kind: 'pair', userId, displayName: vector.display_name }),
        vector.expected_uri,
        'iOS pair encode',
      );
      assert.equal(
        android.encodeFriendPair(userId, vector.display_name),
        vector.expected_uri,
        'Android pair encode',
      );
    });
  }
});

// ===========================================================================
// Source-level guards — the audit's headline findings are properties of the
// current tree. If one of these fails, a finding in
// docs/ops/QR-PAIRING-AUDIT-IOS.md has changed and the doc must be re-checked.
// ===========================================================================

function walkSwift(dir) {
  const out = [];
  for (const entry of readdirSync(dir)) {
    const path = join(dir, entry);
    if (statSync(path).isDirectory()) out.push(...walkSwift(path));
    else if (entry.endsWith('.swift')) out.push(path);
  }
  return out;
}

test('Guard F-01: iOS has no camera/barcode *scanner* anywhere in the app sources', () => {
  const files = walkSwift(join(REPO, 'ios'));
  const scannerTokens = [
    'AVCaptureSession',
    'AVCaptureDevice',
    'DataScannerViewController',
    'VNDetectBarcodesRequest',
    'CIDetector',
  ];
  const hits = [];
  for (const file of files) {
    const text = readFileSync(file, 'utf8');
    for (const token of scannerTokens) {
      if (text.includes(token)) hits.push(`${file.replace(REPO + '/', '')}: ${token}`);
    }
  }
  assert.deepEqual(
    hits, [],
    `A QR scanner appeared in iOS. Finding F-01 says pairing on iOS is paste-only — ` +
    `re-audit docs/ops/QR-PAIRING-AUDIT-IOS.md and delete this guard if it is now false.\n${hits.join('\n')}`,
  );
});

test('Guard F-01: NSCameraUsageDescription is declared but unused (misleading permission prompt)', () => {
  const projectYml = readFileSync(join(REPO, 'ios', 'project.yml'), 'utf8');
  assert.match(projectYml, /NSCameraUsageDescription/, 'camera usage string disappeared: update F-01');
  const files = walkSwift(join(REPO, 'ios'));
  const cameraApi = files.filter((f) => /AVCapture|DataScanner|VNDetectBarcodes/.test(readFileSync(f, 'utf8')));
  assert.deepEqual(cameraApi, [], 'camera API appeared: the usage string is no longer dead weight');
});

test('Guard F-04: iOS friend import has no self-pair guard and no friend cap', () => {
  const appState = readFileSync(join(REPO, 'ios', 'LinkUp', 'AppState.swift'), 'utf8');
  const addOrUpdate = appState.slice(appState.indexOf('private func addOrUpdateFriend'));
  const body = addOrUpdate.slice(0, addOrUpdate.indexOf('\n    }'));
  assert.ok(!/ownUserId/.test(body), 'self-pair guard appeared in addOrUpdateFriend: update F-04');
  assert.ok(!/count\s*[<>]=?\s*\d/.test(body), 'friend cap appeared in addOrUpdateFriend: update F-04');
});

test('Guard F-05: an incoming MSG from an unpaired sender is stored but never listed', () => {
  const appState = readFileSync(join(REPO, 'ios', 'LinkUp', 'AppState.swift'), 'utf8');
  const messagesView = readFileSync(join(REPO, 'ios', 'LinkUp', 'Views', 'MessagesView.swift'), 'utf8');
  // processDeliveredFrame appends .msg frames without consulting pairedFriends …
  assert.ok(/case \.msg:/.test(appState));
  assert.ok(!/pairedFriends\.contains[\s\S]{0,80}case \.msg/.test(appState));
  // … and the Messages tab only ever renders threads for paired friends.
  assert.match(messagesView, /ForEach\(appState\.pairedFriends\)/);
  assert.ok(
    !/unpaired|unknownSender|stranger/i.test(messagesView),
    'an unpaired-sender UI appeared: update F-05',
  );
});

test('Guard F-12: no way to remove a paired friend (no onDelete / swipeActions / unpair)', () => {
  const files = walkSwift(join(REPO, 'ios'));
  const hits = files.filter((f) => /onDelete|swipeActions|unpair|removeFriend|deleteFriend/.test(readFileSync(f, 'utf8')));
  assert.deepEqual(hits.map((f) => f.replace(REPO + '/', '')), [], 'friend removal appeared: update F-12');
});
