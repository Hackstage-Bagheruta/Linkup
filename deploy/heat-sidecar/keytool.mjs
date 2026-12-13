#!/usr/bin/env node
/**
 * HEAT-SIDECAR key tool: derives the **public** half of a heat signing seed and writes the
 * public-keys-only trust table the uplink validates itself against
 * (`HEAT_ORG_KEYS_PATH`, parsed by `server/heatmap/server.mjs` as `[{key_id, pk}]`).
 *
 * A seed never leaves this process: `pk` prints the public key and `src_id` only, and `table`
 * writes public keys only, so an operator can paste the result next to a build without leaking a
 * secret. `deploy/heat-sidecar/install.sh` calls this; it is runnable on its own.
 *
 * Usage:
 *   node deploy/heat-sidecar/keytool.mjs pk <seed-hex> [key-id]
 *   node deploy/heat-sidecar/keytool.mjs table <seed-hex> <key-id> <out-file> [label]
 *
 * Exit: 0 ok, 2 bad usage/seed, 1 something else failed.
 */

import fs from 'node:fs';
import path from 'node:path';
import { keyFromSeed, srcIdFor } from '../../core/heatmap/heatmap.mjs';

const SEED_RE = /^[0-9a-f]{64}$/;

function die(message) {
  process.stderr.write(`${message}\n`);
  process.exit(2);
}

function keyId(value) {
  const n = Number(value);
  if (!Number.isInteger(n) || n < 1 || n > 8) die(`key_id must be an integer in 1..8, got '${value}'`);
  return n;
}

function derive(seedHex, id, label) {
  if (typeof seedHex !== 'string' || !SEED_RE.test(seedHex)) {
    die('seed must be exactly 64 lowercase hex characters (32 bytes, RFC 8032)');
  }
  const { publicKey } = keyFromSeed(seedHex);
  return { key_id: id, pk: publicKey.toString('hex'), src_id: srcIdFor(publicKey).toString('hex'), label };
}

const [mode, seedHex, ...rest] = process.argv.slice(2);

if (mode === 'pk') {
  const key = derive(seedHex, rest[0] === undefined ? 1 : keyId(rest[0]));
  process.stdout.write(`${JSON.stringify({ key_id: key.key_id, pk: key.pk, src_id: key.src_id })}\n`);
} else if (mode === 'table') {
  const outFile = rest[1];
  if (!outFile) die('table needs <key-id> <out-file> [label]');
  const key = derive(seedHex, keyId(rest[0]), rest[2] ?? 'heat uplink signing key (public half)');
  const doc = [{ key_id: key.key_id, pk: key.pk, label: key.label }];
  fs.mkdirSync(path.dirname(path.resolve(outFile)), { recursive: true });
  fs.writeFileSync(outFile, `${JSON.stringify(doc, null, 2)}\n`, { mode: 0o644 });
  process.stdout.write(`${JSON.stringify({ key_id: key.key_id, pk: key.pk, src_id: key.src_id })}\n`);
} else {
  die('usage: keytool.mjs pk <seed-hex> [key-id] | keytool.mjs table <seed-hex> <key-id> <out-file> [label]');
}
