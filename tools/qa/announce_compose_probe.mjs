/**
 * QA probe: read the published announcements back over GET /device/v1/announcements with a real
 * device token, and apply the EXACT gate the iOS receive path applies
 * (ios/LinkUp/Models/AnnouncementsSync.swift, AnnouncementDTO.verifiedAnnouncement):
 *
 *     if let ttlSec, ttlSec != Int(frame.ttlSec) { return nil }
 *     if let expiresTs, expiresTs != frame.expiresAt { return nil }
 *
 * Prints one line per announcement: what the desk chose, what the frame says, and whether a phone
 * would show it.
 */
import crypto from 'node:crypto';
import { keyFromSeed, signedBytes, srcIdFor } from '../../core/reports/report.mjs';

const API = process.env.QA_API || 'http://127.0.0.1:8788';
const ENROLL_DOMAIN = 'linkup-org-enroll-v1';
const HEADER_LEN = 38;

const hex = (b) => Buffer.from(b).toString('hex');

function enrollPreimage(ts, pkHex) {
  const head = Buffer.from(ENROLL_DOMAIN, 'ascii');
  const buf = Buffer.alloc(head.length + 4 + 32);
  head.copy(buf, 0);
  buf.writeUInt32BE(ts >>> 0, head.length);
  Buffer.from(pkHex, 'hex').copy(buf, head.length + 4);
  return buf;
}

async function call(method, path, { token = null, body = null } = {}) {
  const headers = { accept: 'application/json' };
  if (token) headers.authorization = `Bearer ${token}`;
  if (body !== null) headers['content-type'] = 'application/json';
  const res = await fetch(API + path, { method, headers, body: body === null ? undefined : JSON.stringify(body) });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* non-JSON */ }
  return { status: res.status, json, text };
}

/**
 * Verify a frame the way the PHONE does, not the way the server says it did: key_id in 1..8, the
 * `src_id` bound to the key, and the Ed25519 signature over header||payload (docs/SPEC.md §7.1).
 * Same three checks as `ios/LinkUp/.../OrganizerKeyStore.verify` and the Android key store.
 */
function verifyAsPhone(frameHex, orgKeys) {
  const frame = Buffer.from(frameHex, 'hex');
  const hopCount = frame[3];
  const payloadLen = frame.readUInt16BE(36);
  const traceEnd = HEADER_LEN + 8 * hopCount;
  const payload = frame.subarray(traceEnd, traceEnd + payloadLen);
  const sig = frame.subarray(traceEnd + payloadLen);
  const keyId = payload[0];
  const pkHex = orgKeys[keyId];
  if (!pkHex) return { ok: false, reason: `unknown_key:${keyId}` };
  const pk = Buffer.from(pkHex, 'hex');
  if (!srcIdFor(pk).equals(frame.subarray(20, 28))) return { ok: false, reason: 'src_id' };
  const verified = crypto.verify(null, signedBytes(frame.subarray(0, HEADER_LEN), payload), crypto.createPublicKey({
    key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pk]), format: 'der', type: 'spki',
  }), sig);
  return verified ? { ok: true, keyId } : { ok: false, reason: 'signature' };
}

/** header bytes 14..18 created_at (u32 BE), 18..20 ttl_sec (u16 BE) — docs/SPEC.md §5.2 */
function frameClock(frameHex) {
  const b = Buffer.from(frameHex, 'hex');
  return { createdAt: b.readUInt32BE(14), ttlSec: b.readUInt16BE(18), expiresAt: b.readUInt32BE(14) + b.readUInt16BE(18) };
}

async function main() {
  const seedHex = crypto.randomBytes(32).toString('hex');
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const pk = hex(publicKey);
  const ts = Math.floor(Date.now() / 1000);
  const sig = hex(crypto.sign(null, enrollPreimage(ts, pk), privateKey));
  const enrolled = await call('POST', '/device/v1/enroll', { body: { install_pubkey: pk, ts, sig } });
  console.log(`POST /device/v1/enroll -> ${enrolled.status} token_kind=${enrolled.json?.token_kind} src_id=${hex(srcIdFor(publicKey))}`);
  const deviceToken = enrolled.json?.device_token;

  // QA_ORG_PK_HEX = "<key_id>:<64 hex>", e.g. the live desk's pinned public key 1:fc7e...
  const orgKey = process.env.QA_ORG_PK_HEX || '';
  const [pkId, pkHex] = orgKey.split(':');
  const orgKeys = pkHex ? { [Number(pkId)]: pkHex } : null;
  if (orgKeys) console.log(`verifying frames as a phone would, organizer key ${pkId} = ${pkHex}\n`);

  const feed = await call('GET', '/device/v1/announcements', { token: deviceToken });
  console.log(`GET /device/v1/announcements (device bearer) -> ${feed.status}, ${feed.json?.announcements?.length ?? 0} row(s), server_time=${feed.json?.server_time}\n`);

  let shown = 0;
  let dropped = 0;
  for (const a of feed.json?.announcements ?? []) {
    const f = frameClock(a.frame_hex);
    const problems = [];
    if (a.ttl_sec !== undefined && a.ttl_sec !== f.ttlSec) problems.push(`ttl_sec ${a.ttl_sec} != frame ${f.ttlSec}`);
    if (a.expires_ts !== undefined && a.expires_ts !== f.expiresAt) problems.push(`expires_ts ${a.expires_ts} != frame ${f.expiresAt}`);
    if (a.created_at !== undefined && a.created_at !== f.createdAt) problems.push(`created_at ${a.created_at} != frame ${f.createdAt}`);
    const asPhone = orgKeys ? verifyAsPhone(a.frame_hex, orgKeys) : null;
    if (asPhone && !asPhone.ok) problems.push(`phone verification: ${asPhone.reason}`);
    const verdict = problems.length ? 'iOS DROPS IT' : 'phone shows it';
    if (problems.length) dropped += 1; else shown += 1;
    console.log(`- ${JSON.stringify(a.title)}`);
    console.log(`    desk row : created_at=${a.created_at} ttl_sec=${a.ttl_sec} expires_ts=${a.expires_ts}  (=> organizer expiry ${a.expires_ts - a.created_at} s)`);
    console.log(`    signed   : created_at=${f.createdAt} ttl_sec=${f.ttlSec} expires_at=${f.expiresAt}  (${a.frame_hex.length / 2} B BCAST 0x03)`);
    if (asPhone) {
      console.log(`    phone    : ${asPhone.ok ? `signature verified against key ${asPhone.keyId}, src_id bound` : `frame rejected: ${asPhone.reason}`}`);
    }
    console.log(`    verdict  : ${verdict}${problems.length ? ': ' + problems.join('; ') : ''}   [server-reported verify: ${JSON.stringify(a.verify)}]`);
  }
  console.log(`\n${shown} shown by a phone, ${dropped} dropped by the iOS receive gate`);
  return dropped;
}

main().then((dropped) => { process.exitCode = 0; if (process.argv.includes('--fail-on-drop')) process.exitCode = dropped ? 1 : 0; });
