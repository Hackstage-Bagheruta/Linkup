/**
 * LINKUP-EVENT-TRIAGE tests (deliverable 3): the reader's verdicts, and the one command's behaviour when the Mac
 * half is unavailable.
 *
 * The fixtures under `fixtures/events/` reproduce three runs that matter:
 *
 *   (a) `ania-0809-stale-bond.jsonl` — the 08:09 run from bus msg 10046: a stale OS Bluetooth bond at T
 *       (`gatt_disconnect reason=stale_bond`), the peer's FRIEND_REQ at T+22 s whose ACK was queued with
 *       `had_identified_link=false`, and the next IDENTITY-carrying `gatt_connect` at T+60 s. The tool must name
 *       `stale_bond+no-identified-link` and must not blame the radio.
 *   (b) `rares-1015-responder.jsonl` + `ania-1015-initiator.jsonl` — a healthy pair, which must come out `ok` on
 *       both phones and must produce a cross-phone `PAIR TRACE` line saying the ACK arrived.
 *   (c) `find-only-no-pairing.jsonl` — a run with zero pairing events, which must exit non-zero so a silent run is
 *       never read as a healthy one.
 *
 * `console-ack-capture.txt` covers the DEBUG `LINKUP-ACK` path: those stages go to stdout, not into the jsonl, so a
 * console capture has to be triaged by the same command or the finest stage detail is unreachable in the field.
 *
 * The `pull_and_triage.sh` cases drive the real script with a fake `xcrun` on PATH, so the one command is exercised
 * end to end on a host with no Xcode and no device — everything except the USB copy itself.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, '..', '..');
const tool = path.join(repoRoot, 'tools', 'ios', 'triage_events.mjs');
const puller = path.join(repoRoot, 'tools', 'ios', 'pull_and_triage.sh');
const fixtures = path.join(here, 'fixtures', 'events');
const fx = (name) => path.join(fixtures, name);

const STALE_BOND = fx('ania-0809-stale-bond.jsonl');
const RESPONDER = fx('rares-1015-responder.jsonl');
const INITIATOR = fx('ania-1015-initiator.jsonl');
const NO_PAIRING = fx('find-only-no-pairing.jsonl');
const CONSOLE = fx('console-ack-capture.txt');

/** Run the tool and return { status, stdout, stderr }. Never throws on a non-zero exit. */
function runTriage(args) {
  const res = spawnSync(process.execPath, [tool, ...args], { encoding: 'utf8', cwd: repoRoot });
  return { status: res.status, stdout: res.stdout ?? '', stderr: res.stderr ?? '' };
}

test('every fixture the tests use exists', () => {
  for (const file of [tool, puller, STALE_BOND, RESPONDER, INITIATOR, NO_PAIRING, CONSOLE]) {
    assert.ok(fs.existsSync(file), `missing ${file}`);
  }
});

// ---------------------------------------------------------------------------------------------------------------
// (a) the 08:09 stale-bond run
// ---------------------------------------------------------------------------------------------------------------

test('(a) the 08:09 run is named stale_bond+no-identified-link, not a radio fault', () => {
  const { status, stdout } = runTriage(['--build', '3369b81', STALE_BOND]);
  assert.equal(status, 0, 'a file WITH a pairing trace must exit 0');
  assert.match(stdout, /FAILED STAGE: stale_bond\+no-identified-link/);
  assert.match(stdout, /had_identified_link=false/);
  assert.match(stdout, /gatt_disconnect reason=stale_bond/);
  // The chronological reconstruction: request first, ACK queued 900 ms later, recovery connect after it.
  const reqAt = stdout.indexOf('rx FRIEND_REQ');
  const queuedAt = stdout.indexOf('pairing_ack_queued');
  const connectAt = stdout.indexOf('gatt_connect');
  assert.ok(reqAt > 0 && queuedAt > reqAt, 'the REQ must be printed before the queued ACK');
  assert.ok(connectAt > queuedAt, 'the recovery gatt_connect must be printed after the queued ACK');
  // And the run must not be blamed on the radio.
  assert.match(stdout, /Find opened 2 time\(s\), NI session used 0 time\(s\)/);
  assert.match(stdout, /the fault is UPSTREAM of the radio/);
});

test('(a) the recovery is timed, which is the question msg 10046 asked', () => {
  const { stdout } = runTriage([STALE_BOND]);
  assert.match(stdout, /The next gatt_connect for that peer came \+38s after the ACK was queued/);
});

test('(a) the FIND and UWB numbers are counted, not described', () => {
  const { stdout } = runTriage([STALE_BOND]);
  assert.match(stdout, /find_sessions\s+2\s+find_uwb_used\s+0/);
  assert.match(stdout, /velocity_sample 2 {2}by source: /);
  assert.match(stdout, /find_gate 2, refusals: no_peer_token=2/);
  assert.match(stdout, /uwb_exchange 6: req=1 ans=1 ok=0 defer=1 stale=1 unknownPeer=1 wrongPeer=1/);
  assert.match(stdout, /uwb_sample {2}5/);
  assert.match(stdout, /distance {4}min=210cm p50=244cm p90=261cm max=268cm/);
  assert.match(stdout, /direction {3}0\/5 samples with has_direction=true \(0%\)/);
});

test('(a) permissions are stated as inferred, never as read', () => {
  const { stdout } = runTriage([STALE_BOND]);
  assert.match(stdout, /LOG-v1 writes NO permission event/);
  assert.match(stdout, /bluetooth {3}ALLOWED \(inferred\)/);
  assert.match(stdout, /motion {6}ALLOWED \(inferred\)/);
  assert.match(stdout, /location {4}NOT EVIDENCED/);
  assert.match(stdout, /notifications {2}not observable in LOG-v1/);
});

test('the build is labelled when given and explicitly unknown when not', () => {
  assert.match(runTriage(['--build', 'deadbee', STALE_BOND]).stdout, /build {6}deadbee/);
  assert.match(runTriage([STALE_BOND]).stdout, /build {6}not recorded — LOG-v1 has no build field/);
});

// ---------------------------------------------------------------------------------------------------------------
// (b) the healthy pair
// ---------------------------------------------------------------------------------------------------------------

test('(b) a healthy pair is ok on both phones and the ACK is shown arriving', () => {
  const { status, stdout } = runTriage([RESPONDER, INITIATOR]);
  assert.equal(status, 0);
  const okLines = stdout.match(/FAILED STAGE: ok/g) ?? [];
  assert.equal(okLines.length, 2, 'both files must report the handshake completed');
  assert.match(stdout, /=== PAIR TRACE ===/);
  assert.match(stdout, /ACK ee55ff66 {2}b2b2b2b2b2b2b2b2 -> a1a1a1a1a1a1a1a1 {2}ARRIVED/);
  assert.match(stdout, /FRIEND_ACK: 1 arrived, 0 written-but-never-read/);
  assert.match(stdout, /FRIEND_CONFIRM seen both ways: 1/);
  assert.match(stdout, /cross-file: 1\/1 FRIEND_ACK arrived/);
});

test('(b) one file cannot make the cross-phone claim, and says so', () => {
  const single = runTriage([RESPONDER]);
  assert.equal(single.status, 0);
  // No pair section without a second file: the arrival claim needs both phones.
  assert.doesNotMatch(single.stdout, /=== PAIR TRACE ===/);
  assert.match(single.stdout, /"The ACK was written but never arrived" is a two-file claim/);
  // And this phone's own view is complete: the responder saw the whole handshake.
  assert.match(single.stdout, /FAILED STAGE: ok/);
});

// ---------------------------------------------------------------------------------------------------------------
// (c) a run with zero pairing events, and the console-capture path
// ---------------------------------------------------------------------------------------------------------------

test('(c) a run with no pairing trace exits non-zero and says why', () => {
  const { status, stdout, stderr } = runTriage([NO_PAIRING]);
  assert.equal(status, 3, 'a silent run must fail the pipeline, not pass it');
  assert.match(stdout, /NO PAIRING TRACE/);
  assert.match(stderr, /FAIL — no pairing trace in find-only-no-pairing\.jsonl/);
  assert.match(stderr, /must not be read as "pairing worked"/);
});

test('(c) a healthy file and a silent file in one run still fails', () => {
  const { status, stderr } = runTriage([RESPONDER, NO_PAIRING]);
  assert.equal(status, 3);
  assert.match(stderr, /no pairing trace in find-only-no-pairing\.jsonl/);
});

test('the DEBUG LINKUP-ACK console capture is triaged, not ignored', () => {
  const { status, stdout } = runTriage([CONSOLE]);
  assert.equal(status, 0, 'console stages are a pairing trace too');
  assert.match(stdout, /stages-> ack_built -> ack_queued -> ack_written/);
  assert.match(stdout, /identifiedLink=true/);
  assert.match(stdout, /FAILED STAGE: ack-sent-unconfirmed/);
  assert.match(stdout, /1 LINKUP-ACK console line\(s\)|3 LINKUP-ACK console line\(s\)/);
});

test('--quiet keeps the verdict and the stage list, and drops the per-row timeline', () => {
  const loud = runTriage([STALE_BOND]);
  const quiet = runTriage(['--quiet', STALE_BOND]);
  assert.equal(quiet.status, 0);
  assert.match(quiet.stdout, /FAILED STAGE: stale_bond\+no-identified-link/);
  assert.match(quiet.stdout, /stages-> req -> prompt -> ack_built -> ack_queued/);
  assert.doesNotMatch(quiet.stdout, /rx FRIEND_REQ/);
  assert.ok(quiet.stdout.length < loud.stdout.length, '--quiet must actually be shorter');
});

// ---------------------------------------------------------------------------------------------------------------
// argument handling
// ---------------------------------------------------------------------------------------------------------------

test('a missing file is an IO error, not an empty verdict', () => {
  const { status, stderr } = runTriage([path.join(fixtures, 'does-not-exist.jsonl')]);
  assert.equal(status, 1);
  assert.match(stderr, /no such file/);
});

test('no arguments prints usage and exits 1', () => {
  const { status, stderr } = runTriage([]);
  assert.equal(status, 1);
  assert.match(stderr, /usage: node tools\/ios\/triage_events\.mjs/);
});

test('an unknown flag is refused instead of being read as a file name', () => {
  const { status, stderr } = runTriage(['--wat', STALE_BOND]);
  assert.equal(status, 1);
  assert.match(stderr, /unknown flag --wat/);
});

// ---------------------------------------------------------------------------------------------------------------
// the pure helpers, imported directly
// ---------------------------------------------------------------------------------------------------------------

test('quantile interpolates and survives one sample and none', async () => {
  const { quantile } = await import(tool);
  assert.equal(quantile([], 0.5), null);
  assert.equal(quantile([7], 0.9), 7);
  assert.equal(quantile([1, 2, 3, 4], 0.5), 2.5);
  assert.equal(quantile([1, 2, 3, 4], 0), 1);
  assert.equal(quantile([1, 2, 3, 4], 1), 4);
});

test('the console field parser reads the ack stage arguments', async () => {
  const { parseConsoleFields } = await import(tool);
  assert.deepEqual(parseConsoleFields('msg=ee55 dst=a1a1 identifiedLink=false freeSlots=3'), {
    msg: 'ee55',
    dst: 'a1a1',
    identifiedLink: 'false',
    freeSlots: '3',
  });
});

test('offsets are printed the way a field reader counts them', async () => {
  const { fmtOffset } = await import(tool);
  assert.equal(fmtOffset(1000, 1000), '+0ms');
  assert.equal(fmtOffset(2000, 1000), '+1.0s');
  assert.equal(fmtOffset(23_000, 1000), '+22s');
  assert.equal(fmtOffset(61_000, 1000), '+1m00s');
  assert.equal(fmtOffset(1000, 61_000), '-1m00s');
});

// ---------------------------------------------------------------------------------------------------------------
// deliverable 2: the one command, driven by a fake xcrun (no Mac, no device)
// ---------------------------------------------------------------------------------------------------------------

/**
 * A stand-in for `xcrun` that answers `devicectl list devices` and `devicectl device copy from` by copying a fixture
 * into the `--destination` the real devicectl would write. Everything else exits 1, like the real one.
 */
function fakeXcrun(dir, { devices, sourceFixture }) {
  const bin = path.join(dir, 'bin');
  fs.mkdirSync(bin, { recursive: true });
  const script = path.join(bin, 'xcrun');
  fs.writeFileSync(
    script,
    `#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == "devicectl list devices" ]]; then
  printf 'Name   Identifier\\n'
  ${devices.map((d) => `printf 'Phone  %s\\n' '${d}'`).join('\n  ')}
  exit 0
fi
if [[ "$1 $2 $3 $4" == "devicectl device copy from" ]]; then
  dest=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --destination) dest="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  [[ -n "$dest" ]] || { echo "no --destination" >&2; exit 1; }
  cp '${sourceFixture}' "$dest"
  exit 0
fi
echo "fake xcrun: unsupported: $*" >&2
exit 1
`,
    { mode: 0o755 },
  );
  return bin;
}

function runPuller(bin, args) {
  const res = spawnSync('bash', [puller, ...args], {
    encoding: 'utf8',
    cwd: repoRoot,
    env: { ...process.env, PATH: `${bin}:${process.env.PATH ?? ''}` },
  });
  return { status: res.status, stdout: res.stdout ?? '', stderr: res.stderr ?? '' };
}

test('pull_and_triage copies with devicectl, names the file per device and triages it', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pull-triage-'));
  try {
    const bin = fakeXcrun(dir, { devices: ['ANIA-UDID-0001'], sourceFixture: STALE_BOND });
    const out = path.join(dir, 'logs');
    const { status, stdout } = runPuller(bin, ['--out', out, '--build', 'abc1234', 'ANIA-UDID-0001']);
    assert.equal(status, 0, stdout);
    const files = fs.readdirSync(out).filter((name) => name.endsWith('.jsonl'));
    assert.equal(files.length, 1, 'one pulled file per device');
    assert.match(files[0], /^ANIA-UDID-0001-\d{8}T\d{6}Z\.jsonl$/, 'name carries the device and the UTC stamp');
    assert.match(stdout, /triage: 1 file\(s\)/);
    // The verdict of the real fixture, through the real one command.
    assert.match(stdout, /FAILED STAGE: stale_bond\+no-identified-link/);
    assert.match(stdout, /build {6}abc1234/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('pull_and_triage refuses a device devicectl does not list', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pull-missing-'));
  try {
    const bin = fakeXcrun(dir, { devices: ['SOME-OTHER-PHONE'], sourceFixture: STALE_BOND });
    const { status, stderr } = runPuller(bin, ['--out', path.join(dir, 'logs'), 'NOBODY-UDID']);
    assert.notEqual(status, 0, 'an unknown UDID must fail the command');
    assert.match(stderr, /FAIL no connected device matches 'NOBODY-UDID'/);
    assert.match(stderr, /devices devicectl can see right now/);
    assert.match(stderr, /SOME-OTHER-PHONE/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('pull_and_triage fails when the copy produced an empty container file', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pull-empty-'));
  try {
    const empty = path.join(dir, 'empty.jsonl');
    fs.writeFileSync(empty, '');
    const bin = fakeXcrun(dir, { devices: ['ANIA-UDID-0002'], sourceFixture: empty });
    const { status, stderr } = runPuller(bin, ['--out', path.join(dir, 'logs'), 'ANIA-UDID-0002']);
    assert.notEqual(status, 0);
    assert.match(stderr, /FAIL the copy produced an empty file/);
    assert.match(stderr, /linkup-events\.jsonl is empty or absent/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('pull_and_triage says what to do when xcrun itself is missing', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pull-noxcrun-'));
  try {
    const bin = path.join(dir, 'bin');
    fs.mkdirSync(bin, { recursive: true });
    // A PATH with neither xcrun nor a Mac: exactly the Linux host.
    const res = spawnSync('bash', [puller, 'ANY-UDID'], {
      encoding: 'utf8',
      cwd: repoRoot,
      env: { ...process.env, PATH: `${bin}:/usr/bin:/bin` },
    });
    assert.equal(res.status, 2);
    assert.match(res.stderr, /FAIL xcrun not found/);
    assert.match(res.stderr, /node tools\/ios\/triage_events\.mjs <file\.jsonl>/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------------------------------------------
// FIND-DIRECTION-TELEMETRY (task b38f79f6): `find_bearing` — one record per OBTAINED Find arrow, the two candidate
// bearings the own-velocity solver chose between, and — with `--truth` — the error distribution that names the
// failure mode. The fixture reproduces the report this task exists to explain: a walk whose four arrows all drew the
// MIRROR of the friend (truth 210 deg, drawn 32/35/30/33, rival 167/170/165/168, margins 9-15 %), and a second walk
// after a real turn whose arrows are centred and had no rival basin at all.
// ---------------------------------------------------------------------------------------------------------------

const MIRROR_WALK = fx('find-bearing-mirror-walk.jsonl');

test('the find_bearing fixture exists and holds seven arrows across two walks', () => {
  assert.ok(fs.existsSync(MIRROR_WALK), `${MIRROR_WALK} is missing`);
  const records = fs.readFileSync(MIRROR_WALK, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.equal(records.length, 7);
  assert.ok(records.every((r) => r.ev === 'find_bearing'));
  assert.ok(records.every((r) => r.peer === null), 'a find_bearing record never names the peer');
  assert.deepEqual([...new Set(records.map((r) => r.detail.walk))].sort(), [1, 2]);
});

test('a file with no find_bearing records says so instead of an empty section', () => {
  const { stdout } = runTriage([INITIATOR]);
  assert.match(stdout, /FIND BEARINGS — ania-1015-initiator\.jsonl/);
  assert.match(stdout, /find_bearing 0: no Find arrow was obtained in this run\./);
});

test('the per-walk table prints the candidate pair, the separation and the margin', () => {
  const { stdout } = runTriage([MIRROR_WALK]);
  assert.match(stdout, /find_bearing 7 record\(s\) across 2 walk\(s\)/);
  assert.match(stdout, /source\s+velocity 7/);
  assert.match(stdout, /candidates\s+4\/7 carried a rival basin · 0 marked mirror_ambiguous/);
  assert.match(stdout, /pair: a 32\/35\/30\/33 \| b 167\/170\/165\/168 \| sep 135\/135\/135\/135 \| margin_pct 12\/9\/15\/11/);
  // The second walk had no rival basin, so the record's -1 sentinel prints as a dash rather than a made-up zero.
  assert.match(stdout, /pair: a - \| b - \| sep - \| margin_pct -/);
  assert.match(stdout, /fresh 4\/4/);
});

test('without --truth the report describes the pairs and says what is missing', () => {
  const { stdout } = runTriage([MIRROR_WALK]);
  assert.match(stdout, /no --truth given: the table above describes every arrow and BOTH candidates/);
  assert.doesNotMatch(stdout, /vs truth/);
  assert.doesNotMatch(stdout, /mirror\s+\d\/\d/);
});

test('--truth turns the table into an error distribution and names a mirror failure', () => {
  const { stdout } = runTriage(['--truth', '1:210', '--truth', '2:130', MIRROR_WALK]);
  assert.match(stdout, /vs truth\s+-178\/-175\/180\/-177 deg signed/);
  assert.match(stdout, /wedge\s+0\/4 inside ±25°/);
  // The sentence the whole section exists to produce: the pick was the wrong basin.
  assert.match(stdout, /mirror\s+4\/4 drawn arrows were FURTHER from the truth than the candidate they beat/);
  assert.match(
    stdout,
    /note: walk 1: 4\/4 arrows drew the wrong side of the walk.*MIRROR BASIN \(median margin 12%\), not noise and not a constant offset/s,
  );
  // The honest walk after a real turn is not dragged into the verdict of the bad one.
  assert.match(stdout, /vs truth\s+-2\/2\/1 deg signed/);
  assert.match(stdout, /wedge\s+3\/3 inside ±25°/);
  assert.match(stdout, /note: walk 2: errors are centred \(mean 0\.3°, median 1\.0°\)/);
});

test('--truth with plain degrees applies to every walk, so a one-walk file needs no ordinal', () => {
  const { stdout } = runTriage(['--truth', '210', MIRROR_WALK]);
  assert.match(stdout, /truth\s+210 deg/);
  // Walk 2 (truth is really 130) is then judged against 210 too — the report says so by the numbers it prints.
  assert.match(stdout, /vs truth\s+-82\/-78\/-79 deg signed/);
});

test('--truth rejects a non-number and an unknown flag stays an error', () => {
  assert.equal(runTriage(['--truth', 'west', MIRROR_WALK]).status, 1);
  assert.equal(runTriage(['--truth', MIRROR_WALK]).status, 1);
  assert.equal(runTriage(['--true-bearing', '210', MIRROR_WALK]).status, 1);
});
