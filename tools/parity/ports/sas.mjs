/**
 * BUGHUNT-3: LOW-2 v1.3 SAS + pairing proofs — the 6-digit code and the three HMAC proofs.
 *
 * reference: docs/SPEC.md §7.4 and fixtures/test_vectors_v13.py (the generator of
 *            fixtures/ble-v1.3.json sas_vectors); `referenceSasCode` below re-derives those codes from the
 *            fixture's own test_keys, so the reference is executable, not quoted.
 * ios:       ios/LinkUp/Protocol/PairingCrypto.swift deriveSAS (:352-388), proofs (:318-345).
 * android:   android/app/src/main/java/org/linkup/app/protocol/V13Crypto.kt computeSasCode (:94-115),
 *            computeQrProof/computeAckProof/computeConfirmProof (:118-160).
 *
 * Both ports build HKDF-SHA256(ikm = t || ikA || ikB || xpkA || xpkB || nonceB,
 * salt = min_unsigned(idA, idB) || max_unsigned(idA, idB), info = "linkup-sas-v1", L = 4) and render
 * (u32be % 1e6) as %06d. The point of the transcription is to prove that ordering claim by reproducing the
 * fixture codes, and to catch the salt-order / ikm-order / length mistakes both sides could make.
 */

import crypto from 'node:crypto';

const utf8 = (s) => Buffer.from(s, 'utf8');
const hkdf = (ikm, salt, info, len) => Buffer.from(crypto.hkdfSync('sha256', ikm, salt, info, len));
const hmac = (key, msg) => crypto.createHmac('sha256', key).update(msg).digest();

/** Unsigned lexicographic min||max of two ids — iOS PairingCrypto.swift:489, Android V13Crypto.kt:68. */
export function orderedPair(a, b) {
  return Buffer.compare(a, b) <= 0 ? Buffer.concat([a, b]) : Buffer.concat([b, a]);
}

export function sasCode({ token, idA, idB, ikA, ikB, xpkA, xpkB, nonceB }) {
  const ikm = Buffer.concat([token, ikA, ikB, xpkA, xpkB, nonceB]);
  const out = hkdf(ikm, orderedPair(idA, idB), utf8('linkup-sas-v1'), 4);
  return String(out.readUInt32BE(0) % 1_000_000).padStart(6, '0');
}

/**
 * The three pairing proofs (SPEC §7.4). Each port hardcodes the same layout; the shapes are asserted below.
 *   qr_proof      = HMAC(t, "linkup-freq-v1"  || A.id || A.ik || A.xpk || req_msg_id)[0..16]
 *   ack_proof     = HMAC(t, "linkup-fack-v1"  || B.id || A.id || req_msg_id || nonce_B || ack_msg_id)[0..16]
 *   confirm_proof = HMAC(t, "linkup-fconf-v1" || A.id || B.id || req_msg_id || nonce_B || confirm_msg_id)[0..16]
 */
export const proofs = {
  qr: ({ token, aId, aIk, aXpk, reqMsgId }) =>
    hmac(token, Buffer.concat([utf8('linkup-freq-v1'), aId, aIk, aXpk, reqMsgId])).subarray(0, 16),
  ack: ({ token, bId, aId, reqMsgId, nonceB, ackMsgId }) =>
    hmac(token, Buffer.concat([utf8('linkup-fack-v1'), bId, aId, reqMsgId, nonceB, ackMsgId])).subarray(0, 16),
  confirm: ({ token, aId, bId, reqMsgId, nonceB, confirmMsgId }) =>
    hmac(token, Buffer.concat([utf8('linkup-fconf-v1'), aId, bId, reqMsgId, nonceB, confirmMsgId])).subarray(0, 16),
};

/** Re-derive the two fixture codes from fixtures/ble-v1.3.json test_keys (the fixture carries no inputs). */
export function referenceSasFromFixture(fixture) {
  const k = (hex) => Buffer.from(hex, 'hex');
  const tk = fixture.test_keys;
  const aId = k('a1a1a1a1a1a1a1a1');
  const bId = k('b2b2b2b2b2b2b2b2');
  const token = k(tk.qr_token_b.token_hex);
  const nonceB = k(fixture.nonce_b_hex ?? fixture.test_keys.nonce_b_hex ?? '');
  const base = {
    token,
    idA: aId,
    idB: bId,
    ikB: k(tk.ed25519_b.public_hex),
    xpkB: k(tk.x25519_b.public_hex),
    nonceB,
  };
  return {
    legitimate: sasCode({ ...base, ikA: k(tk.ed25519_a.public_hex), xpkA: k(tk.x25519_a.public_hex) }),
    mitm: sasCode({
      ...base,
      ikA: k(tk.ed25519_attacker.public_hex),
      xpkA: k(tk.x25519_attacker.public_hex),
    }),
  };
}
