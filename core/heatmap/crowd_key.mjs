/**
 * PRIV-KEYLINK — the crowd uplink key is NOT the anonymous report key.
 *
 * Before: POST /crowd (and the dark POST /grid) were signed with the LOW-6 AnonymousReportKey, whose public key
 * is also the author of REPORT frames that carry lat_e6/lon_e6. The server could therefore join "this install
 * was in zone Z at minute M" to "this install filed report R at (lat, lon)".
 *
 * After: the crowd key is derived one-way from the report seed:
 *
 *   crowd_seed = HKDF-SHA256(ikm = report_seed (32 B), salt = 32 zero bytes, info = "linkup-crowd-key-v1", L = 32)
 *   crowd key  = Ed25519 key pair from crowd_seed (RFC 8032)
 *
 * - No new storage and no migration: every install that has a report seed already has its crowd key.
 * - One-way: from the crowd public key (or seed) nobody can get the report key, and the two public keys share no
 *   visible relation, so the server cannot link crowd uplinks to reports by key.
 * - Stable per install: the 60 s rate limit and the one-vote-per-device dedup (HEAT.md §3.3/§4) still hold.
 * - Wire unchanged: the field is still `install_pubkey`, the preimages are unchanged; only the key differs.
 * - Report signatures are untouched (LOW-6 vectors do not move).
 */
import crypto from 'node:crypto';
import { keyFromSeed, sha256 } from './heatmap.mjs';

export const CROWD_KEY = Object.freeze({
  hkdfHash: 'sha256',
  hkdfSaltHex: '00'.repeat(32),
  hkdfInfo: 'linkup-crowd-key-v1',
  seedBytes: 32,
});

const hex = (b) => Buffer.from(b).toString('hex');

/** 32-byte crowd seed (hex) from the 32-byte anonymous report seed (hex). */
export function deriveCrowdSeed(reportSeedHex) {
  if (typeof reportSeedHex !== 'string' || !/^[0-9a-f]{64}$/.test(reportSeedHex)) {
    throw new RangeError('report seed must be 64 lowercase hex chars');
  }
  const out = crypto.hkdfSync(
    CROWD_KEY.hkdfHash,
    Buffer.from(reportSeedHex, 'hex'),
    Buffer.from(CROWD_KEY.hkdfSaltHex, 'hex'),
    Buffer.from(CROWD_KEY.hkdfInfo, 'ascii'),
    CROWD_KEY.seedBytes,
  );
  return hex(Buffer.from(out));
}

/** The crowd key pair: { seedHex, privateKey, publicKey (32 B) }. */
export function crowdKeyFromReportSeed(reportSeedHex) {
  const seedHex = deriveCrowdSeed(reportSeedHex);
  const k = keyFromSeed(seedHex);
  return { seedHex, privateKey: k.privateKey, publicKey: k.publicKey };
}

/** HEAT.md §3.1: SHA-256(install_pubkey)[0..8] must not be all-00 or all-ff. */
export function isUsableInstallPubkey(pk32) {
  const h = sha256(pk32).subarray(0, 8);
  return !(h.every((b) => b === 0x00) || h.every((b) => b === 0xff));
}
