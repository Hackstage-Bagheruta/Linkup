#!/usr/bin/env node
/**
 * ANNOUNCE-KEY: print what a phone must trust to verify this desk, in the one form a phone can take.
 *
 * The desk signs every announcement, stage update, RESOLVE and HEATMAP frame with ORG_SIGNING_SEED_HEX
 * (server/org/announce.mjs `signBcast`, core/reports `buildResolveFrame`). A phone verifies with the
 * matching PUBLIC key from its own organizer table (SPEC §7.1/§7.2): src_id = SHA-256(pk)[0..8], then
 * Ed25519 over header || payload. So the only thing a phone needs is `kid` + `pk`.
 *
 * This tool reads the SEED on the desk host and prints the PUBLIC half plus the import URI. The seed is
 * never printed, never written, and never leaves the process.
 *
 *   sudo node tools/org/desk_org_uri.mjs --env-file /etc/linkup-org/org.env
 *   node tools/org/desk_org_uri.mjs --seed-file /root/desk-seed.hex --key-id 2
 *   node tools/org/desk_org_uri.mjs --pk-hex <64 hex>          # pk only, no seed needed
 *   node tools/org/desk_org_uri.mjs --env-file ... --json      # machine-readable
 *
 * Exit codes: 0 printed, 2 bad arguments, 3 no usable signing material.
 */

import fs from 'node:fs';
import path from 'node:path';
import { keyFromSeed, srcIdFor } from '../../core/reports/report.mjs';

const MIN_KEY_ID = 1;
const MAX_KEY_ID = 8;

function die(code, message) {
  process.stderr.write(`desk_org_uri: ${message}\n`);
  process.exit(code);
}

function parseEnvFile(file) {
  const text = fs.readFileSync(file, 'utf8');
  const out = {};
  for (const line of text.split('\n')) {
    const m = /^\s*([A-Z0-9_]+)\s*=\s*(.*)$/.exec(line);
    if (!m) continue;
    let value = m[2].trim();
    if ((value.startsWith("'") && value.endsWith("'")) || (value.startsWith('"') && value.endsWith('"'))) {
      value = value.slice(1, -1);
    }
    out[m[1]] = value;
  }
  return out;
}

function parseArgs(argv) {
  const args = { keyId: null, label: 'Desk', json: false };
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    const next = () => {
      const v = argv[i + 1];
      if (v === undefined) die(2, `${a} needs a value`);
      i += 1;
      return v;
    };
    switch (a) {
      case '--env-file': args.envFile = next(); break;
      case '--seed-file': args.seedFile = next(); break;
      case '--seed-hex': args.seedHex = next(); break;
      case '--pk-hex': args.pkHex = next(); break;
      case '--key-id': args.keyId = Number(next()); break;
      case '--label': args.label = next(); break;
      case '--json': args.json = true; break;
      case '-h':
      case '--help': args.help = true; break;
      default: die(2, `unknown argument ${a}`);
    }
  }
  return args;
}

const args = parseArgs(process.argv.slice(2));
if (args.help) {
  process.stdout.write(fs.readFileSync(new URL(import.meta.url), 'utf8').split('*/')[0].replace(/^#!.*\n/, ''));
  process.exit(0);
}

let seedHex = args.seedHex ?? null;
let keyId = args.keyId;

if (args.envFile) {
  if (!fs.existsSync(args.envFile)) die(3, `${args.envFile} is not readable (run this on the desk host, as root)`);
  const env = parseEnvFile(args.envFile);
  seedHex = seedHex ?? env.ORG_SIGNING_SEED_HEX ?? null;
  if (keyId === null && env.ORG_SIGNING_KEY_ID) keyId = Number(env.ORG_SIGNING_KEY_ID);
  if (!seedHex) die(3, `${path.basename(args.envFile)} carries no ORG_SIGNING_SEED_HEX`);
}
if (args.seedFile) {
  if (!fs.existsSync(args.seedFile)) die(3, `${args.seedFile} is not readable`);
  seedHex = seedHex ?? fs.readFileSync(args.seedFile, 'utf8').replace(/[\s\r\n]/g, '');
}
if (keyId === null) keyId = 1;

if (!Number.isInteger(keyId) || keyId < MIN_KEY_ID || keyId > MAX_KEY_ID) {
  die(2, `key id must be an integer in ${MIN_KEY_ID}..${MAX_KEY_ID} (the desk may not sign with 0)`);
}

let pkHex;
if (seedHex) {
  if (!/^[0-9a-f]{64}$/.test(seedHex)) die(2, 'the signing seed must be exactly 64 lowercase hex characters');
  pkHex = keyFromSeed(seedHex).publicKey.toString('hex');
} else if (args.pkHex) {
  pkHex = args.pkHex.trim().toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(pkHex)) die(2, '--pk-hex must be 64 hex characters (32-byte Ed25519 public key)');
} else {
  die(3, 'no signing material: pass --env-file, --seed-file, --seed-hex or --pk-hex');
}

const srcIdHex = srcIdFor(Buffer.from(pkHex, 'hex')).toString('hex');
const label = (args.label ?? '').trim() || 'Desk';
const uri = `linkup://org?v=1&kid=${keyId}&pk=${pkHex}&l=${encodeURIComponent(label)}`;

if (args.json) {
  process.stdout.write(`${JSON.stringify({
    key_id: keyId, pk: pkHex, src_id: srcIdHex, label, uri,
  }, null, 2)}\n`);
} else {
  process.stdout.write([
    `key_id  ${keyId}`,
    `pk      ${pkHex}`,
    `src_id  ${srcIdHex}`,
    '',
    'phone import URI (paste on the phone, or render it as a QR):',
    uri,
    '',
    'The phone must show this src_id in its organizer table before any desk frame can verify.',
    '',
  ].join('\n'));
}
