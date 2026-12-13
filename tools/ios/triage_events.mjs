#!/usr/bin/env node
/**
 * LINKUP-EVENT-TRIAGE: turn a pulled `linkup-events.jsonl` into a decision.
 *
 * WHY THIS EXISTS. iOS writes `linkup-events.jsonl` (LOG-v1) into the app's Documents; the pull is a manual Mac
 * step (`docs/ops/IOS-UWB-SPIKE.md` §7) and every run after that was interpreted by ad-hoc `grep`s, so traces were
 * pulled and then not used. This script is the missing last mile: one command, one page, and a VERDICT that says
 * what the run proves and what it cannot.
 *
 * WHAT IT READS. Any number of files. A `.jsonl` of LOG-v1 records is the normal case. A capture that also holds
 * the DEBUG `LINKUP-ACK ...` console lines (`AppState.ackStageLog`, which prints to stdout and NOT into the jsonl)
 * is read too, so `xcrun devicectl device console` output can be triaged with the same command — the ack stages
 * then appear as `ack_built` / `ack_queued` / `ack_written` / `ack_received` / `ack_matched` / `ack_dropped` rows
 * in the pairing timeline instead of being shown as "no stage recorded".
 *
 * EVERY CLAIM BELOW COMES FROM A FIELD THIS REPO ACTUALLY WRITES. The event names and keys are the ones in
 * `ios/LinkUp/Logging/EventLogger.swift`, the ACK stage strings are `AppState.ackStageLog`'s, the `stale_bond`
 * reason is `LinkUpBLEManager.handleDisconnectError`, and the exchange counters are the `range_token_*` lines
 * `UWBRangeTokenExchange` emits through `onEvent`. Where LOG-v1 carries nothing (build sha, permission decisions),
 * this script says so instead of inventing a number.
 *
 * EXIT CODES. 0 = every input file has a pairing trace. 3 = at least one file has no pairing event at all, so a
 * silent run stays visible instead of looking like a healthy one. 1 = usage or IO error (bad flag, missing file).
 *
 * USAGE
 *   node tools/ios/triage_events.mjs <file.jsonl> [<file.jsonl> ...]
 *   node tools/ios/triage_events.mjs --build 7ee8b4a <file.jsonl> ...     # label the run with the build it came from
 *   node tools/ios/triage_events.mjs --now 1797080000000 <file.jsonl> ... # reference time for "age" (default: last record)
 *   node tools/ios/triage_events.mjs --quiet <file.jsonl> ...             # section summaries only, no timelines
 *
 * Node only, no dependencies (`node --test` runs it in CI, see `tools/ios/event_triage.test.mjs`).
 */

import fs from 'node:fs';
import path from 'node:path';

const PAIR_FRAME_TYPES = new Set(['FRIEND_REQ', 'FRIEND_ACK', 'FRIEND_CONFIRM']);
const CONSOLE_ACK = /LINKUP-ACK\s+(ack_[a-z]+)\s*(.*)$/;
/** Two anchors for the same peer closer than this are one pairing attempt, not two. */
const ATTEMPT_MERGE_MS = 120_000;
/** How far before an attempt's first anchor a `gatt_disconnect`/`peer_seen` still explains it. */
const ATTEMPT_LOOKBACK_MS = 90_000;

// ---------------------------------------------------------------------------------------------------------------
// argv
// ---------------------------------------------------------------------------------------------------------------

function usage(problem) {
  if (problem) process.stderr.write(`triage_events: ${problem}\n\n`);
  process.stderr.write(
    'usage: node tools/ios/triage_events.mjs [--build <sha>] [--now <epoch-ms>] [--quiet] <file.jsonl> [...]\n',
  );
  process.exit(1);
}

function parseArgs(argv) {
  const out = { files: [], build: null, nowMs: null, quiet: false };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--build') {
      out.build = argv[++i] ?? usage('--build needs a value');
    } else if (arg === '--now') {
      const raw = argv[++i] ?? usage('--now needs an epoch-ms value');
      const value = Number(raw);
      if (!Number.isFinite(value)) usage(`--now is not a number: ${raw}`);
      out.nowMs = value;
    } else if (arg === '--quiet') {
      out.quiet = true;
    } else if (arg === '-h' || arg === '--help') {
      usage(null);
    } else if (arg.startsWith('--')) {
      usage(`unknown flag ${arg}`);
    } else {
      out.files.push(arg);
    }
  }
  if (out.files.length === 0) usage('name at least one .jsonl file');
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// reading
// ---------------------------------------------------------------------------------------------------------------

/**
 * One input file, parsed twice: `records` are LOG-v1 objects, `console` are the DEBUG `LINKUP-ACK` lines that never
 * make it into the jsonl. Unparseable lines are counted, never silently dropped — a truncated tail is normal when a
 * file is copied while the app is writing, and the reader should say so.
 */
function readFile(file) {
  const text = fs.readFileSync(file, 'utf8');
  const records = [];
  const consoleAck = [];
  let badLines = 0;
  for (const rawLine of text.split('\n')) {
    const line = rawLine.trim();
    if (line === '') continue;
    if (line.startsWith('{')) {
      try {
        const record = JSON.parse(line);
        if (record && typeof record === 'object') records.push(record);
        else badLines += 1;
      } catch {
        badLines += 1;
      }
      continue;
    }
    const ack = CONSOLE_ACK.exec(line);
    if (ack) {
      consoleAck.push({
        stage: ack[1],
        fields: parseConsoleFields(ack[2]),
        tsMs: guessConsoleTimestamp(line),
      });
    }
  }
  const ts = records.map((r) => r.ts_ms).filter((v) => Number.isFinite(v)).sort((a, b) => a - b);
  return {
    file,
    name: path.basename(file),
    records,
    consoleAck,
    badLines,
    firstTs: ts.length ? ts[0] : null,
    lastTs: ts.length ? ts[ts.length - 1] : null,
  };
}

/** `msg=ab12 dst=cd34 identifiedLink=false freeSlots=2 req=none` -> a plain object of strings. */
function parseConsoleFields(text) {
  const fields = {};
  for (const match of text.matchAll(/([A-Za-z_]+)=(\S+)/g)) fields[match[1]] = match[2];
  return fields;
}

function guessConsoleTimestamp(line) {
  const iso = /(\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(?:\.\d+)?Z?)/.exec(line);
  if (iso) {
    const parsed = Date.parse(iso[1].replace(' ', 'T'));
    if (Number.isFinite(parsed)) return parsed;
  }
  return null;
}

// ---------------------------------------------------------------------------------------------------------------
// small formatters
// ---------------------------------------------------------------------------------------------------------------

const isNum = (v) => typeof v === 'number' && Number.isFinite(v);

function fmtTime(tsMs) {
  if (!isNum(tsMs)) return '?';
  return new Date(tsMs).toISOString().replace('.000Z', 'Z');
}

function fmtOffset(tsMs, baseTs) {
  if (!isNum(tsMs) || !isNum(baseTs)) return '?';
  const delta = tsMs - baseTs;
  const sign = delta < 0 ? '-' : '+';
  const abs = Math.abs(delta);
  if (abs < 1000) return `${sign}${abs}ms`;
  if (abs < 60_000) return `${sign}${(abs / 1000).toFixed(abs < 10_000 ? 1 : 0)}s`;
  const minutes = Math.floor(abs / 60_000);
  const seconds = Math.round((abs % 60_000) / 1000);
  return `${sign}${minutes}m${String(seconds).padStart(2, '0')}s`;
}

function pct(part, whole) {
  if (!whole) return 'n/a';
  return `${((100 * part) / whole).toFixed(0)}%`;
}

/** Nearest-rank quantile with linear interpolation between the two neighbours. */
function quantile(values, q) {
  const sorted = [...values].sort((a, b) => a - b);
  if (sorted.length === 0) return null;
  if (sorted.length === 1) return sorted[0];
  const pos = (sorted.length - 1) * q;
  const low = Math.floor(pos);
  const high = Math.ceil(pos);
  if (low === high) return sorted[low];
  return sorted[low] + (sorted[high] - sorted[low]) * (pos - low);
}

/** `true`/`false` from a JSON boolean or the DEBUG console's `identifiedLink=true` string. */
function boolish(value) {
  if (typeof value === 'boolean') return value;
  if (value === 'true') return true;
  if (value === 'false') return false;
  return undefined;
}

const hex = (v) => (typeof v === 'string' && v.length ? v : '');
const shortPeer = (v) => (typeof v === 'string' && v.length >= 8 ? v.slice(0, 8) : hex(v) || '-');

function detailOf(record) {
  const detail = record && typeof record.detail === 'object' && record.detail !== null ? record.detail : {};
  return detail;
}

function countBy(items, keyFn) {
  const out = new Map();
  for (const item of items) {
    const key = keyFn(item) ?? '-';
    out.set(key, (out.get(key) ?? 0) + 1);
  }
  return [...out.entries()].sort((a, b) => b[1] - a[1]);
}

// ---------------------------------------------------------------------------------------------------------------
// header
// ---------------------------------------------------------------------------------------------------------------

function headerSection(input, options) {
  const lines = [];
  const dev = input.records.find((r) => typeof r.dev === 'string')?.dev;
  const launches = input.records.filter((r) => r.ev === 'uwb_caps').length;
  const transportStarts = input.records.filter((r) => r.ev === 'adv_start' || r.ev === 'scan_start').length;
  lines.push(`file       ${input.name}`);
  lines.push(`device     ${dev ? dev : 'no dev field (not a LOG-v1 file?)'}`);
  lines.push(
    `records    ${input.records.length} LOG-v1 + ${input.consoleAck.length} LINKUP-ACK console line(s)` +
      (input.badLines ? ` , ${input.badLines} unparseable line(s) — normal if the copy caught a write in flight` : ''),
  );
  lines.push(
    `window     ${fmtTime(input.firstTs)} .. ${fmtTime(input.lastTs)}` +
      (isNum(input.firstTs) && isNum(input.lastTs) ? `  (${fmtOffset(input.lastTs, input.firstTs)} span)` : ''),
  );
  lines.push(
    `build      ${options.build ?? 'not recorded — LOG-v1 has no build field; pass --build <sha> (the file name from pull_and_triage.sh carries no sha either)'}`,
  );
  lines.push(
    `launches   ${launches} (uwb_caps is written once per launch), ${transportStarts} transport start(s) (adv_start/scan_start)`,
  );
  return lines;
}

// ---------------------------------------------------------------------------------------------------------------
// PAIRING
// ---------------------------------------------------------------------------------------------------------------

/** Every event that can belong to a pairing attempt, normalised into one row shape. */
function pairingRows(input) {
  const rows = [];
  for (const record of input.records) {
    const detail = detailOf(record);
    const ts = isNum(record.ts_ms) ? record.ts_ms : null;
    const peer = hex(record.peer) || hex(record.src) || hex(record.dst) || null;

    if (record.ev === 'rx_frame' || record.ev === 'tx_frame') {
      const type = hex(record.type);
      if (!PAIR_FRAME_TYPES.has(type)) continue;
      rows.push({
        tsMs: ts,
        kind: record.ev === 'rx_frame' ? 'in' : 'out',
        // `in:`/`out:` (not `rx:`/`tx:`) is what pairingAttempts anchors on and classifyAttempt reads.
        stage: `${record.ev === 'rx_frame' ? 'in' : 'out'}:${type}`,
        peer,
        msgId: hex(record.msg_id) || null,
        detail,
        text: `${record.ev === 'rx_frame' ? 'rx' : 'tx'} ${type}${hex(record.msg_id) ? ` msg=${hex(record.msg_id).slice(0, 8)}` : ''}`,
      });
      continue;
    }
    if (record.ev === 'drop') {
      const type = hex(record.type);
      if (type && !PAIR_FRAME_TYPES.has(type)) continue;
      rows.push({
        tsMs: ts,
        kind: 'drop',
        stage: 'drop',
        peer,
        msgId: hex(record.msg_id) || null,
        detail,
        text: `drop type=${type || '?'} reason=${detail.reason ?? '?'}`,
      });
      continue;
    }
    if (record.ev === 'pairing_prompt') {
      rows.push({
        tsMs: ts,
        kind: 'prompt',
        stage: 'prompt',
        peer,
        msgId: hex(record.msg_id) || null,
        detail,
        text: `pairing_prompt state=${detail.state ?? '?'}`,
      });
      continue;
    }
    if (record.ev === 'pairing_ack_queued') {
      rows.push({
        tsMs: ts,
        kind: 'ack_queued',
        stage: 'ack_queued',
        peer,
        msgId: hex(record.msg_id) || null,
        detail,
        text:
          'pairing_ack_queued ' +
          `had_identified_link=${detail.had_identified_link} transport=${detail.transport_running} ` +
          `background=${detail.background_scan} active_sessions=${detail.active_sessions} free_slots=${detail.free_slots}`,
      });
      continue;
    }
    if (record.ev === 'pairing_ack_tx_path') {
      rows.push({
        tsMs: ts,
        kind: 'ack_written',
        stage: 'ack_written',
        peer,
        msgId: hex(record.msg_id) || null,
        detail,
        text: `pairing_ack_tx_path path=${detail.path} ms_since_req=${detail.ms_since_req}`,
      });
      continue;
    }
    if (record.ev === 'gatt_disconnect' || record.ev === 'gatt_connect' || record.ev === 'peer_seen') {
      if (!peer) continue;
      rows.push({
        tsMs: ts,
        kind: 'gatt',
        stage: record.ev,
        peer,
        msgId: null,
        detail,
        text:
          record.ev === 'gatt_disconnect'
            ? `gatt_disconnect reason=${detail.reason ?? '?'}`
            : record.ev === 'gatt_connect'
              ? `gatt_connect mtu=${detail.mtu ?? '?'} w=${detail.w ?? '?'}`
              : `peer_seen rssi=${detail.rssi ?? '?'}`,
      });
      continue;
    }
  }

  // The DEBUG console stages, when the input also holds them.
  for (const line of input.consoleAck) {
    const fields = line.fields;
    const peer = fields.dst ?? fields.src ?? null;
    rows.push({
      tsMs: line.tsMs,
      kind: 'console',
      stage: line.stage,
      peer,
      msgId: fields.msg ?? null,
      detail: fields,
      text: `${line.stage} ${Object.entries(fields).map(([k, v]) => `${k}=${v}`).join(' ')}`.trim(),
    });
  }

  return rows.sort((a, b) => (a.tsMs ?? 0) - (b.tsMs ?? 0));
}

/**
 * Groups rows into attempts. An attempt is anchored on a FRIEND_REQ (either direction) or on a queued ACK that has
 * no REQ in front of it (an initiator whose own request is on the other phone's file), per peer, merged when two
 * anchors for the same peer are closer than ATTEMPT_MERGE_MS.
 */
function pairingAttempts(rows) {
  const anchors = rows.filter(
    (row) =>
      row.stage === 'in:FRIEND_REQ' ||
      row.stage === 'out:FRIEND_REQ' ||
      row.stage === 'in:FRIEND_ACK' ||
      row.stage === 'ack_queued' ||
      row.stage === 'ack_built',
  );
  const attempts = [];
  for (const anchor of anchors) {
    if (!isNum(anchor.tsMs)) continue;
    const peer = anchor.peer ?? anchor.msgId ?? 'unknown';
    const open = attempts.filter((attempt) => attempt.peerKey === peer).at(-1);
    if (open && anchor.tsMs - open.lastAnchorTs <= ATTEMPT_MERGE_MS && anchor.tsMs >= open.lastAnchorTs) {
      open.lastAnchorTs = anchor.tsMs;
      open.msgIds.add(anchor.msgId);
      continue;
    }
    attempts.push({
      peerKey: peer,
      peer,
      startTs: anchor.tsMs,
      lastAnchorTs: anchor.tsMs,
      msgIds: new Set(anchor.msgId ? [anchor.msgId] : []),
      rows: [],
    });
  }
  // Window assignment: each row belongs to the latest attempt of its own peer that starts before it (with lookback
  // for the gatt rows that explain it), and never to an attempt whose next same-peer anchor already started.
  for (const row of rows) {
    if (!isNum(row.tsMs)) continue;
    const peer = row.peer ?? null;
    const candidates = attempts.filter(
      (attempt) =>
        (peer === null || attempt.peerKey === peer || attempt.rows.some((r) => r.msgId && r.msgId === row.msgId)),
    );
    let target = null;
    for (const attempt of candidates) {
      if (row.tsMs >= attempt.startTs - ATTEMPT_LOOKBACK_MS && row.tsMs >= attempt.startTs - ATTEMPT_LOOKBACK_MS) {
        if (!target || attempt.startTs <= row.tsMs + ATTEMPT_LOOKBACK_MS) {
          if (!target || attempt.startTs > target.startTs) target = attempt;
        }
      }
    }
    if (target && row.tsMs >= target.startTs - ATTEMPT_LOOKBACK_MS) target.rows.push(row);
  }
  for (const attempt of attempts) attempt.rows.sort((a, b) => (a.tsMs ?? 0) - (b.tsMs ?? 0));
  return attempts;
}

const STAGE_ORDER = [
  'req',
  'prompt',
  'ack_built',
  'ack_queued',
  'ack_written',
  'ack_received',
  'ack_matched',
  'confirm',
];

/**
 * What each attempt reached, and — when it did not end in two paired friends — the stage that ate it.
 *
 * The labels are chosen so a field log answers "which hop of the handshake failed" in one token:
 *   no-pairing-traffic      nothing pairing-shaped in this file
 *   req-not-ack-queued      the request arrived, no ACK was ever built/queued (drop reason if present)
 *   stale_bond+no-identified-link  a stale OS bond killed the link AND the ACK was queued with no identified link,
 *                           so nothing could carry it (the 08:09 field run)
 *   no-identified-link      ACK queued with had_identified_link=false, no stale bond in the window
 *   ack-not-written         a link existed (had_identified_link=true) but the ACK never went out
 *   ack-sent-unconfirmed    the ACK left this phone; whether it arrived is on the OTHER phone's file
 *   ack-received-not-matched  an ACK came back but did not match a pending request (drop reason if present)
 *   sas-shown-awaiting-confirm  six digits were shown, no FRIEND_CONFIRM yet
 */
function classifyAttempt(attempt) {
  const stages = new Set();
  for (const row of attempt.rows) {
    if (row.stage === 'in:FRIEND_REQ') stages.add('req');
    else if (row.stage === 'out:FRIEND_REQ') stages.add('req');
    else if (row.stage === 'prompt') stages.add('prompt');
    else if (row.stage === 'ack_built') stages.add('ack_built');
    else if (row.stage === 'ack_queued') {
      stages.add('ack_built');
      stages.add('ack_queued');
    } else if (row.stage === 'ack_written') stages.add('ack_written');
    else if (row.stage === 'out:FRIEND_ACK') {
      stages.add('ack_queued');
      stages.add('ack_written');
    } else if (row.stage === 'ack_received') stages.add('ack_received');
    else if (row.stage === 'in:FRIEND_ACK') stages.add('ack_received');
    else if (row.stage === 'ack_matched') stages.add('ack_matched');
    else if (row.stage === 'in:FRIEND_CONFIRM' || row.stage === 'out:FRIEND_CONFIRM') stages.add('confirm');
  }
  const queuedRow = attempt.rows.find((row) => row.kind === 'ack_queued' || row.stage === 'ack_queued');
  const hadIdentifiedLink = queuedRow
    ? boolish(queuedRow.detail.had_identified_link ?? queuedRow.detail.identifiedLink)
    : undefined;
  const staleBond = attempt.rows.some(
    (row) => row.kind === 'gatt' && row.stage === 'gatt_disconnect' && row.detail.reason === 'stale_bond',
  );
  const dropRow = attempt.rows.find((row) => row.kind === 'drop');
  const written = stages.has('ack_written');

  let failedStage = 'ok';
  let explanation = '';
  if (!stages.has('req') && !stages.has('ack_queued')) {
    failedStage = 'no-pairing-traffic';
    explanation = 'no FRIEND_REQ, no queued ACK: this file holds nothing pairing-shaped.';
  } else if (stages.has('confirm')) {
    failedStage = 'ok';
    explanation = 'FRIEND_CONFIRM seen: the handshake completed on this phone.';
  } else if (stages.has('ack_matched') || stages.has('ack_received')) {
    if (stages.has('ack_matched')) {
      failedStage = 'sas-shown-awaiting-confirm';
      explanation = 'six digits were shown; no FRIEND_CONFIRM on this file yet.';
    } else {
      failedStage = dropRow ? `ack-received-not-matched (${dropRow.detail.reason ?? '?'})` : 'ack-received-not-matched';
      explanation = 'an ACK reached the app but did not become six digits.';
    }
  } else if (!stages.has('ack_queued')) {
    failedStage = dropRow ? `req-not-ack-queued (${dropRow.detail.reason ?? '?'})` : 'req-not-ack-queued';
    explanation = 'the request arrived but no ACK was built or queued.';
  } else if (!written) {
    if (staleBond && hadIdentifiedLink === false) {
      failedStage = 'stale_bond+no-identified-link';
      explanation =
        'a stale OS Bluetooth bond (CBError 14) killed the link and the ACK was queued with had_identified_link=false, ' +
        'so there was no route to carry it until the peer was rediscovered and its IDENTITY read.';
    } else if (hadIdentifiedLink === false) {
      failedStage = 'no-identified-link';
      explanation =
        'the ACK was queued with had_identified_link=false: no IDENTITY-identified peripheral existed for the peer.';
    } else {
      failedStage = 'ack-not-written';
      explanation = 'a link existed (had_identified_link=true) and the ACK still never reached the transport.';
    }
  } else {
    failedStage = 'ack-sent-unconfirmed';
    explanation =
      'the ACK left this phone. Whether it arrived is decided by the other phone\'s file — pass both files to see the ' +
      'cross-phone answer in PAIR TRACE.';
  }

  // When the ACK was queued and nothing carried it, the first gatt_connect for that peer afterwards is the recovery
  // the field run asked about ("next identity at T+60 s"): name its delay, because "it recovered later" and "it never
  // recovered" are different bugs.
  let recoveryMs = null;
  if (queuedRow && !written && isNum(queuedRow.tsMs)) {
    const reconnect = attempt.rows.find(
      (row) => row.kind === 'gatt' && row.stage === 'gatt_connect' && isNum(row.tsMs) && row.tsMs > queuedRow.tsMs,
    );
    if (reconnect) {
      recoveryMs = reconnect.tsMs - queuedRow.tsMs;
      explanation +=
        ` The next gatt_connect for that peer came ${fmtOffset(reconnect.tsMs, queuedRow.tsMs)} after the ACK was` +
        ' queued (the IDENTITY read), and still nothing wrote it.';
    } else {
      explanation += ' No gatt_connect for that peer followed at all inside this attempt.';
    }
  }

  return {
    stages: [...STAGE_ORDER].filter((stage) => stages.has(stage)),
    failedStage,
    recoveryMs,
    explanation,
    hadIdentifiedLink,
    staleBond,
    dropped: dropRow ? dropRow.detail.reason ?? '?' : null,
    msgIds: [...attempt.msgIds].filter(Boolean),
  };
}

function pairingSection(inputs, options) {
  const lines = [];
  let attemptsTotal = 0;
  const perFile = [];
  for (const input of inputs) {
    const rows = pairingRows(input);
    const attempts = pairingAttempts(rows);
    attemptsTotal += attempts.length;
    perFile.push({ input, attempts });

    lines.push(`file ${input.name}`);
    const gatt = rows.filter((row) => row.kind === 'gatt');
    const disconnects = gatt.filter((row) => row.stage === 'gatt_disconnect');
    const staleBonds = disconnects.filter((row) => row.detail.reason === 'stale_bond');
    lines.push(
      `  gatt        ${gatt.filter((r) => r.stage === 'gatt_connect').length} connect, ` +
        `${disconnects.length} disconnect` +
        (staleBonds.length ? `, ${staleBonds.length} of them stale_bond (Forget Device needed)` : '') +
        `, ${gatt.filter((r) => r.stage === 'peer_seen').length} peer_seen`,
    );
    const identities = (detailOfLastRelayStats(input).identity_connects ?? 0);
    if (identities) lines.push(`  identity    relay_stats.identity_connects=${identities} (IDENTITY reads that happened)`);

    if (attempts.length === 0) {
      lines.push(
        '  NO PAIRING TRACE: no FRIEND_REQ, no FRIEND_ACK, no pairing_prompt, no pairing_ack_queued, no LINKUP-ACK stage line.',
      );
      lines.push('    This file cannot say anything about pairing. A silent run is a failed pull or a run that never');
      lines.push('    reached pairing — either way it must not be read as "pairing worked".');
      continue;
    }

    attempts.forEach((attempt, index) => {
      const verdict = classifyAttempt(attempt);
      const base = attempt.startTs;
      const promptState = attempt.rows.filter((row) => row.kind === 'prompt').map((row) => row.detail.state);
      lines.push(
        `  attempt ${index + 1}  peer=${shortPeer(attempt.peer)}  started=${fmtTime(attempt.startTs)}` +
          (verdict.msgIds.length ? `  msg=${verdict.msgIds.map((m) => m.slice(0, 8)).join(',')}` : ''),
      );
      if (!options.quiet) {
        for (const row of attempt.rows) lines.push(`    ${fmtOffset(row.tsMs, base).padStart(7)}  ${row.text}`);
      }
      lines.push(`    stages-> ${verdict.stages.length ? verdict.stages.join(' -> ') : '(none)'}`);
      if (promptState.length) lines.push(`    prompt-> ${promptState.join(', ')}`);
      lines.push(
        `    FAILED STAGE: ${verdict.failedStage} — ${verdict.explanation}` +
          (verdict.dropped ? ` (drop reason ${verdict.dropped})` : ''),
      );
    });
  }
  return { lines, attemptsTotal, perFile };
}

function detailOfLastRelayStats(input) {
  const stats = input.records.filter((record) => record.ev === 'relay_stats');
  return stats.length ? detailOf(stats[stats.length - 1]) : {};
}

function pairTraceSection(inputs) {
  if (inputs.length < 2) return { lines: [], note: null };
  const lines = [];
  const acksOut = new Map();
  const acksIn = new Map();
  const confirmsOut = new Map();
  const confirmsIn = new Map();
  for (const input of inputs) {
    const dev = input.records.find((r) => typeof r.dev === 'string')?.dev ?? input.name;
    for (const record of input.records) {
      const type = hex(record.type);
      const msgId = hex(record.msg_id);
      if (!msgId) continue;
      const key = `${msgId}|${dev}`;
      if (record.ev === 'tx_frame' && type === 'FRIEND_ACK') acksOut.set(msgId, { dev, tsMs: record.ts_ms });
      if (record.ev === 'rx_frame' && type === 'FRIEND_ACK') acksIn.set(msgId, { dev, tsMs: record.ts_ms });
      if (record.ev === 'tx_frame' && type === 'FRIEND_CONFIRM') confirmsOut.set(msgId, { dev });
      if (record.ev === 'rx_frame' && type === 'FRIEND_CONFIRM') confirmsIn.set(msgId, { dev });
      void key;
    }
  }
  lines.push(`files ${inputs.length}`);
  if (acksOut.size === 0 && acksIn.size === 0) {
    lines.push('  no FRIEND_ACK frames in any file: nothing to cross-check.');
    return { lines, note: 'cross-file: no FRIEND_ACK frames to compare' };
  }
  let arrived = 0;
  let lost = 0;
  for (const [msgId, sent] of acksOut) {
    const received = acksIn.get(msgId);
    if (received && received.dev !== sent.dev) {
      arrived += 1;
      lines.push(`  ACK ${msgId.slice(0, 8)}  ${sent.dev} -> ${received.dev}  ARRIVED`);
    } else {
      lost += 1;
      lines.push(
        `  ACK ${msgId.slice(0, 8)}  written on ${sent.dev}  ARRIVED NOWHERE in these files` +
          '  (the responder queued it and the transport reported a write; no initiator read it)',
      );
    }
  }
  for (const [msgId, received] of acksIn) {
    if (acksOut.has(msgId)) continue;
    lines.push(`  ACK ${msgId.slice(0, 8)}  read on ${received.dev}, written on no file here (counterpart missing)`);
  }
  const confirmCount = [...confirmsOut.keys()].filter((m) => confirmsIn.has(m)).length;
  lines.push(`  FRIEND_ACK: ${arrived} arrived, ${lost} written-but-never-read. FRIEND_CONFIRM seen both ways: ${confirmCount}`);
  return {
    lines,
    note: `cross-file: ${arrived}/${arrived + lost} FRIEND_ACK arrived`,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// FIND
// ---------------------------------------------------------------------------------------------------------------

function findSection(input) {
  const lines = [];
  const stats = input.records.filter((record) => record.ev === 'relay_stats');
  const last = stats.at(-1);
  const detail = last ? detailOf(last) : {};
  const findSessions = isNum(detail.find_sessions) ? detail.find_sessions : null;
  const findUwbUsed = isNum(detail.find_uwb_used) ? detail.find_uwb_used : null;
  lines.push(`relay_stats ${stats.length} record(s)${last ? `, last at ${fmtTime(last.ts_ms)}` : ''}`);
  lines.push(
    `find_sessions   ${findSessions ?? 'absent'}   find_uwb_used   ${findUwbUsed ?? 'absent'}` +
      (findSessions && findUwbUsed === 0
        ? '   <- Find was opened and the NI session never started: the fault is UPSTREAM of the radio'
        : ''),
  );

  const velocity = input.records.filter((record) => record.ev === 'velocity_sample');
  const sources = countBy(velocity, (record) => detailOf(record).source);
  lines.push(
    `velocity_sample ${velocity.length}` +
      (velocity.length ? `  by source: ${sources.map(([key, n]) => `${key}=${n}`).join(' ')}` : ''),
  );
  if (velocity.length === 0 && findSessions) {
    lines.push('  no velocity_sample while Find was open: Motion & Fitness denied, or OwnVelocitySource never started.');
  }

  const gate = input.records.filter((record) => record.ev === 'find_gate');
  if (gate.length) {
    const refusals = countBy(gate, (record) => detailOf(record).refusal);
    lines.push(`find_gate ${gate.length}, refusals: ${refusals.map(([k, n]) => `${k}=${n}`).join(' ')}`);
    const base = input.lastTs ?? gate.at(-1).ts_ms;
    for (const record of gate.slice(-6)) {
      const refusal = detailOf(record).refusal;
      lines.push(
        `  ${fmtOffset(record.ts_ms, base).padStart(7)}  refusal=${refusal}  ${String(detailOf(record).line ?? '').slice(0, 140)}`,
      );
    }
  } else {
    lines.push('find_gate 0 records: this build predates UWB-FIND-GATE-DIAG, so a refused start is invisible here.');
  }

  const exchange = input.records.filter((record) => record.ev === 'uwb_exchange');
  const buckets = { req: 0, ans: 0, ok: 0, defer: 0, stale: 0, unknownPeer: 0, wrongPeer: 0, other: 0 };
  for (const record of exchange) {
    const line = String(detailOf(record).line ?? '');
    if (line.includes('range_token_request_sent')) buckets.req += 1;
    else if (line.includes('range_token_request_deferred')) buckets.defer += 1;
    else if (line.includes('range_token_response_sent')) buckets.ans += 1;
    else if (line.includes('range_token_response_accepted')) buckets.ok += 1;
    else if (line.includes('reason=stale_token')) buckets.stale += 1;
    else if (line.includes('reason=unknownPeer')) buckets.unknownPeer += 1;
    else if (line.includes('reason=wrongPeer')) buckets.wrongPeer += 1;
    else buckets.other += 1;
  }
  lines.push(
    `uwb_exchange ${exchange.length}: req=${buckets.req} ans=${buckets.ans} ok=${buckets.ok} defer=${buckets.defer} ` +
      `stale=${buckets.stale} unknownPeer=${buckets.unknownPeer} wrongPeer=${buckets.wrongPeer}` +
      (buckets.other ? ` other=${buckets.other}` : ''),
  );
  if (exchange.length === 0 && findSessions) {
    lines.push(
      '  no exchange line while Find was open: the RANGE (0x08) token exchange never even started' +
        ' (UWB-FIND-TOKEN bundle, or the DEBUG flag off).',
    );
  }
  return {
    lines,
    findSessions,
    findUwbUsed,
    velocityCount: velocity.length,
    exchange: buckets,
    gateRefusals: gate.length,
  };
}

// ---------------------------------------------------------------------------------------------------------------
// UWB
// ---------------------------------------------------------------------------------------------------------------

function uwbSection(input) {
  const lines = [];
  const samples = input.records.filter((record) => record.ev === 'uwb_sample');
  const caps = input.records.filter((record) => record.ev === 'uwb_caps');
  if (caps.length) {
    const detail = detailOf(caps.at(-1));
    lines.push(`uwb_caps    ${Object.entries(detail).map(([key, value]) => `${key}=${value}`).join(' ')}`);
  }
  if (samples.length === 0) {
    lines.push('uwb_sample  0: no spike samples in this run (the spike screen was not open, or this is a Find-only run).');
    return { lines, count: 0 };
  }
  const distances = [];
  let noFinite = 0;
  let direction = 0;
  const ages = [];
  for (const record of samples) {
    const detail = detailOf(record);
    if (isNum(detail.distance_cm)) {
      if (detail.distance_cm < 0) noFinite += 1;
      else distances.push(detail.distance_cm);
    }
    if (detail.has_direction === true) direction += 1;
    if (isNum(detail.age_ms)) ages.push(detail.age_ms);
  }
  lines.push(`uwb_sample  ${samples.length}  (${noFinite} with no finite distance)`);
  if (distances.length) {
    lines.push(
      `distance    min=${Math.min(...distances)}cm p50=${Math.round(quantile(distances, 0.5))}cm ` +
        `p90=${Math.round(quantile(distances, 0.9))}cm max=${Math.max(...distances)}cm`,
    );
  }
  lines.push(
    `direction   ${direction}/${samples.length} samples with has_direction=true (${pct(direction, samples.length)})` +
      '  — a distance without direction is the expected iPhone 15 Pro result; Find derives its own bearing',
  );
  if (ages.length) {
    const stale = ages.filter((age) => age > 1000).length;
    lines.push(
      `age_ms      p50=${Math.round(quantile(ages, 0.5))} p90=${Math.round(quantile(ages, 0.9))} max=${Math.max(...ages)}` +
        `  (${stale} sample(s) older than 1 s)`,
    );
  }
  return { lines, count: samples.length, direction, distances };
}

// ---------------------------------------------------------------------------------------------------------------
// PERMISSIONS (derived: LOG-v1 has no permission event)
// ---------------------------------------------------------------------------------------------------------------

function permissionsSection(input) {
  const lines = [];
  const count = (name) => input.records.filter((record) => record.ev === name).length;
  const findSessions = detailOfLastRelayStats(input).find_sessions ?? 0;
  const velocity = count('velocity_sample');
  const plots = count('radar_plot');
  const caps = input.records.filter((record) => record.ev === 'uwb_caps').at(-1);

  lines.push('LOG-v1 writes NO permission event. Everything below is derived from what the app actually did;');
  lines.push('"inferred" means the run is consistent with that grant, not that iOS told us so.');
  const bluetooth = count('adv_start') + count('scan_start');
  lines.push(
    `bluetooth   ${bluetooth ? `ALLOWED (inferred) — ${bluetooth} adv_start/scan_start, ${count('gatt_connect')} gatt_connect` : 'NOT EVIDENCED — zero adv_start/scan_start: denied, or the run never reached the transport'}`,
  );
  lines.push(
    `motion      ${
      velocity
        ? `ALLOWED (inferred) — ${velocity} velocity_sample`
        : findSessions
          ? 'NOT EVIDENCED while Find was open — Motion & Fitness denied, or OwnVelocitySource never started'
          : 'NO EVIDENCE — Find was never open in this file, so motion was never needed'
    }`,
  );
  lines.push(
    `location    ${plots || count('loc') ? `ALLOWED (inferred) — ${plots} radar_plot, ${count('loc')} loc frame(s)` : 'NOT EVIDENCED — no radar_plot, no loc frame'}`,
  );
  lines.push(
    `nearby-int  ${caps ? `hardware: ${Object.entries(detailOf(caps)).map(([k, v]) => `${k}=${v}`).join(' ')}` : 'no uwb_caps record: NI capabilities unknown for this run'}`,
  );
  lines.push('notifications  not observable in LOG-v1 — check the phone, do not read this file for it.');
  return lines;
}

// ---------------------------------------------------------------------------------------------------------------
// VERDICT
// ---------------------------------------------------------------------------------------------------------------

function verdictSection(perFile, pairNote, inputs) {
  const lines = [];
  const facts = [];
  const limits = [];

  for (const { input, attempts } of perFile) {
    if (attempts.length === 0) {
      facts.push(`${input.name}: NO PAIRING TRACE — nothing here can confirm or deny pairing.`);
      continue;
    }
    const verdicts = attempts.map((attempt) => classifyAttempt(attempt));
    const failed = verdicts.filter((verdict) => verdict.failedStage !== 'ok' && verdict.failedStage !== 'sas-shown-awaiting-confirm');
    const ok = verdicts.filter((verdict) => verdict.failedStage === 'ok').length;
    const named = [...new Set(failed.map((verdict) => verdict.failedStage))];
    facts.push(
      `${input.name}: ${attempts.length} pairing attempt(s), ${ok} completed` +
        (named.length ? `, failed stage(s): ${named.join(', ')}` : '') +
        '.',
    );
  }

  if (pairNote) facts.push(pairNote + '.');

  for (const { input } of perFile) {
    const detail = detailOfLastRelayStats(input);
    const sessions = detail.find_sessions ?? null;
    const used = detail.find_uwb_used ?? null;
    if (sessions !== null) {
      facts.push(
        `${input.name}: Find opened ${sessions} time(s), NI session used ${used} time(s)` +
          (sessions && used === 0
            ? ' — Find never ranged, so any Find symptom here is not the radio.'
            : '.'),
      );
    }
    const samples = input.records.filter((record) => record.ev === 'uwb_sample');
    if (samples.length) {
      const withDirection = samples.filter((record) => detailOf(record).has_direction === true).length;
      facts.push(
        `${input.name}: ${samples.length} UWB spike sample(s), ${withDirection} with a direction (${pct(withDirection, samples.length)}).`,
      );
    }
  }

  limits.push(
    'LOG-v1 records no build sha, no app version and no permission decision, so "which build was this" and "was Motion allowed" are not answerable from the file alone (--build labels it; permissions are inferred in PERMISSIONS).',
  );
  limits.push(
    'A single file can only say what THIS phone did. "The ACK was written but never arrived" is a two-file claim — pass both phones\' files and read PAIR TRACE.',
  );
  limits.push(
    'The ack_written stage is only visible in the jsonl when the transport logged a write (pairing_ack_tx_path / tx_frame FRIEND_ACK). The DEBUG LINKUP-ACK console lines carry the finer stage detail but are not in the jsonl; a console capture passed to this script is read too.',
  );
  if (inputs.some((input) => input.consoleAck.length === 0)) {
    limits.push(
      'No LINKUP-ACK console lines in at least one input, so ack_built/ack_matched detail there is inferred from the transport events instead of read from the stage lines.',
    );
  }
  limits.push(
    'Nothing here proves the radio is fine: a distance sample only says what the OS reported for that configuration.',
  );

  lines.push('WHAT THIS RUN PROVES');
  for (const fact of facts) lines.push(`  * ${fact}`);
  lines.push('WHAT IT CANNOT PROVE');
  for (const limit of limits) lines.push(`  * ${limit}`);
  return lines;
}

// ---------------------------------------------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------------------------------------------

function main() {
  const options = parseArgs(process.argv.slice(2));
  const inputs = [];
  for (const file of options.files) {
    if (!fs.existsSync(file)) {
      process.stderr.write(`triage_events: no such file: ${file}\n`);
      process.exit(1);
    }
    inputs.push(readFile(file));
  }
  if (options.nowMs !== null) {
    for (const input of inputs) input.lastTs = options.nowMs;
  }

  const out = [];
  const rule = (title) => out.push('', `=== ${title} ===`);

  for (const input of inputs) {
    rule(`FILE ${input.name}`);
    out.push(...headerSection(input, options));
  }

  rule('PAIRING');
  const pairing = pairingSection(inputs, options);
  out.push(...pairing.lines);

  let pairNote = null;
  if (inputs.length >= 2) {
    rule('PAIR TRACE');
    const pair = pairTraceSection(inputs);
    out.push(...pair.lines);
    pairNote = pair.note;
  }

  for (const input of inputs) {
    rule(`FIND — ${input.name}`);
    input.findSummary = findSection(input);
    out.push(...input.findSummary.lines);
  }

  for (const input of inputs) {
    rule(`UWB — ${input.name}`);
    input.uwbSummary = uwbSection(input);
    out.push(...input.uwbSummary.lines);
  }

  for (const input of inputs) {
    rule(`PERMISSIONS — ${input.name}`);
    out.push(...permissionsSection(input));
  }

  rule('VERDICT');
  out.push(...verdictSection(pairing.perFile, pairNote, inputs));

  process.stdout.write(out.join('\n') + '\n');

  const silent = pairing.perFile.filter(({ attempts }) => attempts.length === 0);
  if (silent.length) {
    process.stderr.write(
      `\ntriage_events: FAIL — no pairing trace in ${silent.map(({ input }) => input.name).join(', ')}.\n` +
        'That file cannot say anything about pairing: a silent run is a failed pull or a run that never reached\n' +
        'pairing, and must not be read as "pairing worked".\n',
    );
    process.exit(3);
  }
  process.exit(0);
}

if (import.meta.url === `file://${process.argv[1]}`) main();

export { readFile, pairingRows, pairingAttempts, classifyAttempt, quantile, fmtOffset, parseConsoleFields };
