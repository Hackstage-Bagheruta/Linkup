/**
 * ORG-KEYS (announcement key distribution, server half): the desk's organizer PUBLIC key ring.
 *
 * WHY THIS FILE EXISTS. A phone can verify a desk frame (`server/org/announce.mjs`
 * `verifyAnnouncementFrame`, SPEC §5.1/§5.3/§7.1) only if it holds the desk's **public** key at the
 * `key_id` the frame carries: (1) `payload[0]` must be a slot it knows, (2) the frame's `src_id`
 * (header bytes 20..28) must equal `SHA-256(pk)[0..8]`, (3) the 64-byte Ed25519 signature over
 * `header(hops forced 0) || payload` must verify under that `pk`. Nothing in a frame reveals `pk`,
 * and both app trust stores ship empty on purpose (`docs/ops/ANNOUNCE-KEY-TRUST.md` §1), so before
 * this endpoint the only ways to get `pk` onto a handset were a paste (Path A) or a debug-only
 * bundled anchor (Path B). Neither scales past a handful of phones.
 *
 * WHAT IS SERVED, AND WHAT IS NEVER SERVED. `GET /org/v1/keys` carries only public material:
 * `key_id`, `pk_hex` (the 32-byte Ed25519 public key as 64 lowercase hex), `src_id` (derived from
 * `pk_hex`, never stored by hand), `created_ts` and `status`. There is no seed column, no private
 * key, and no path from this file to `ORG_SIGNING_SEED_HEX`: the server hands the seed to
 * `keyFromSeed` (`core/reports/report.mjs`) and only the derived public half ever reaches the
 * database or the wire. `assertPublicKeyShape` re-checks every entry on the way out, so a future
 * edit that tries to publish a secret-bearing field fails loudly at the response edge instead of
 * leaking it quietly.
 *
 * RETIRED KEYS ARE SERVED ON PURPOSE. A rotation must not invalidate frames that were already
 * signed, so the ledger keeps the previous `key_id` slots marked `retired` and the endpoint serves
 * them next to the `active` one. A phone that sees `status: "retired"` keeps verifying old frames
 * with that key and refuses to accept NEW frames under it. The one thing a rotation cannot keep is
 * a NEW key in an OLD slot: `key_id` is the slot (SPEC §3: 1..8, `0` reserved for self-signed),
 * so re-signing a different seed under the same id replaces the served `pk_hex` — that is exactly
 * the blast radius `docs/ops/ANNOUNCE-KEY-TRUST.md` §4 already records, and the reason
 * `deploy/org/install.sh --rotate-key` warns that every phone must re-import.
 *
 * This module is storage + validation only: no HTTP, so the route stays in `server.mjs` and every
 * rule here is unit-testable without a socket.
 */

import crypto from 'node:crypto';
import { one, all, run } from './db.mjs';
import { srcIdFor } from '../../core/reports/report.mjs';

/** SPEC §3/§7.2: organizer keys live in slots 1..8; slot 0 is the self-signed report/vote key. */
export const ORG_KEY_LIMITS = Object.freeze({ minKeyId: 1, maxKeyId: 8, pkHexChars: 64, srcIdHexChars: 16 });

/**
 * The closed status set [RULED for v1]. `active` = the key this desk signs with now; `retired` = a
 * key this desk used to sign with, still served so historic frames verify. A `revoked` status is
 * deliberately NOT defined: revoking a key retroactively is a client-side rejection rule that no
 * shipping build implements, and inventing the word on the wire would let a phone look like it
 * enforced something it does not. A compromised key is handled by rotating to a new slot.
 */
export const ORG_KEY_STATUSES = Object.freeze(['active', 'retired']);

/** The complete field list of one served key. Anything else is a defect (see `assertPublicKeyShape`). */
export const ORG_KEY_FIELDS = Object.freeze(['key_id', 'pk_hex', 'src_id', 'created_ts', 'status']);

/**
 * THE key_id 1 COLLISION, pinned as data. `1` is the slot the live desk signs with
 * (`ORG_SIGNING_KEY_ID=1` by default) AND the slot DEBUG builds bundle the RFC 8032 SPEC §7.2 demo
 * key into (`android/app/src/debug/assets/org_keys.json`, `DeskTrustAnchor.generated.swift`,
 * `fixtures/org/desk_frame.debug.json`). They are different keys with different `src_id`s, so a
 * debug phone that keeps the bundled demo key under id 1 rejects every real desk frame on `src_id`
 * — the precise failure `docs/ops/ANNOUNCE-KEY-TRUST.md` §1 describes. A client must therefore be
 * told, in the response itself, which key wins; this constant is what lets the server say it without
 * guessing what the app bundles.
 */
export const DEBUG_BUNDLED_DEMO_KEY = Object.freeze({
  key_id: 1,
  pk_hex: 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
  src_id: '21fe31dfa154a261',
});

/**
 * The precedence rule, as one closed token. `server_wins`: for every `key_id` listed in
 * `authoritative_key_ids`, the `pk_hex` in THIS response is the desk's key and replaces any
 * locally bundled or previously imported key with the same id. One pk per id is not a preference —
 * it is the shape of the trust table (SPEC §7.2 indexes keys by `key_id`), so a client cannot hold
 * both and must not try.
 */
export const ORG_KEY_PRECEDENCE = 'server_wins';


const HEX64 = /^[0-9a-f]{64}$/;
/**
 * Field names that would mean secret material escaped. Checked by NAME on the way out: a seed is
 * 64 lowercase hex too, so a shape check alone cannot tell `pk_hex` from `seed_hex`.
 */
const SECRET_FIELD = /seed|priv|secret|scrypt|token/i;

/** Lowercase a public key hex, or `null` when it is not 32 bytes of hex. Never invents a value. */
export function normalizePkHex(raw) {
  if (typeof raw !== 'string') return null;
  const pk = raw.trim().toLowerCase();
  return HEX64.test(pk) ? pk : null;
}

/** `src_id` = the first 8 bytes of `SHA-256(pk)`, hex — the same derivation phones apply (SPEC §7.2). */
export function srcIdHexFor(pkHex) {
  const pk = normalizePkHex(pkHex);
  if (!pk) throw new RangeError(`src_id needs a 32-byte public key as 64 hex, got ${JSON.stringify(pkHex)}`);
  return Buffer.from(srcIdFor(Buffer.from(pk, 'hex'))).toString('hex');
}

/**
 * One served key record, validated. `src_id` is always DERIVED here: accepting a caller-supplied
 * value is how a key table ends up disagreeing with itself, and phones reject on `src_id` first.
 */
export function keyRecord({ keyId, pkHex, createdTs, status = 'active' }) {
  const id = Number(keyId);
  if (!Number.isInteger(id) || id < ORG_KEY_LIMITS.minKeyId || id > ORG_KEY_LIMITS.maxKeyId) {
    throw new RangeError(`key_id must be an integer ${ORG_KEY_LIMITS.minKeyId}..${ORG_KEY_LIMITS.maxKeyId}`);
  }
  const pk = normalizePkHex(pkHex);
  if (!pk) throw new RangeError(`key_id ${id}: pk must be ${ORG_KEY_LIMITS.pkHexChars} lowercase hex`);
  if (!ORG_KEY_STATUSES.includes(status)) {
    throw new RangeError(`key_id ${id}: status must be one of ${ORG_KEY_STATUSES.join('|')}`);
  }
  const ts = Number(createdTs);
  if (!Number.isInteger(ts) || ts < 0) throw new RangeError(`key_id ${id}: created_ts must be a unix second`);
  return Object.freeze({ key_id: id, pk_hex: pk, src_id: srcIdHexFor(pk), created_ts: ts, status });
}

/**
 * Parse the `ORG_RETIRED_KEYS` env value / `retiredKeys` option: public keys from an earlier desk
 * key that must stay served after a rotation, given WITHOUT their seed (there is nothing to sign
 * with, and nothing to leak). Accepted spellings, both comma/whitespace separated:
 *
 *   `2:9d61b1…7f60`   (key_id:pk_hex — the shape `tools/org/desk_org_uri.mjs --pk-hex` prints)
 *   `2=9d61b1…7f60`   (`=` for the same thing, so a pasted `key=value` line works)
 *
 * A JSON array of `{key_id, pk_hex}` objects is accepted too, because that is what an operator
 * copying the previous env file's JSON blob will paste. Anything malformed THROWS: a silently
 * ignored retired key means old frames stop verifying with no error anywhere.
 *
 * @returns {ReadonlyArray<{key_id:number, pk_hex:string}>}
 */
export function parseRetiredKeys(raw) {
  if (raw === undefined || raw === null || raw === '') return Object.freeze([]);
  const checkId = (id, what) => {
    if (!Number.isInteger(id) || id < ORG_KEY_LIMITS.minKeyId || id > ORG_KEY_LIMITS.maxKeyId) {
      throw new Error(`${what}: key_id ${id} is outside ${ORG_KEY_LIMITS.minKeyId}..${ORG_KEY_LIMITS.maxKeyId} (SPEC §3)`);
    }
    return id;
  };
  if (Array.isArray(raw)) {
    return Object.freeze(raw.map((entry, i) => {
      const pk = normalizePkHex(entry?.pk_hex ?? entry?.pkHex);
      const id = checkId(Number(entry?.key_id ?? entry?.keyId), `retired key #${i}`);
      if (!pk) throw new Error(`retired key #${i}: expected {key_id, pk_hex} with 64 hex, got ${JSON.stringify(entry)}`);
      return Object.freeze({ key_id: id, pk_hex: pk });
    }));
  }
  if (typeof raw !== 'string') throw new Error('ORG_RETIRED_KEYS must be a string or an array of {key_id, pk_hex}');
  const text = raw.trim();
  if (text === '') return Object.freeze([]);
  if (text.startsWith('[')) {
    let parsed;
    try {
      parsed = JSON.parse(text);
    } catch {
      throw new Error('ORG_RETIRED_KEYS: JSON array did not parse; use "key_id:pk_hex" pairs instead');
    }
    return parseRetiredKeys(parsed);
  }
  return Object.freeze(text.split(/[\s,]+/).filter(Boolean).map((item) => {
    const m = /^(\d{1,2})\s*[:=]\s*([0-9a-fA-F]{64})$/.exec(item);
    if (!m) throw new Error(`ORG_RETIRED_KEYS: "${item}" is not key_id:pk_hex (e.g. 2:${'0'.repeat(64)})`);
    return Object.freeze({ key_id: checkId(Number(m[1]), 'ORG_RETIRED_KEYS'), pk_hex: m[2].toLowerCase() });
  }));
}

/**
 * Bring the ledger in line with the key this process actually signs with, and return every slot.
 *
 * Rotation semantics, in order:
 *  1. keys supplied by `ORG_RETIRED_KEYS` are inserted as `retired` unless that slot is the active
 *     one (the active slot always wins: it is the key this process can sign with);
 *  2. the active slot is upserted — `created_ts` is kept while the public key is unchanged, and
 *     reset to `now` when the slot is re-keyed, so `created_ts` means "when this pk started being
 *     served", not "when the process last restarted";
 *  3. every OTHER slot still marked `active` becomes `retired`: a key this desk no longer signs
 *     with must not be advertised as current, but its `pk_hex` stays served so frames signed
 *     before the rotation keep verifying.
 *
 * @param {object} db  node:sqlite handle from `openDb`
 * @param {{keyId:number, pkHex:string, now:number, retiredKeys?:ReadonlyArray<{key_id:number,pk_hex:string}>}} opts
 * @returns {ReadonlyArray<ReturnType<typeof keyRecord>>} every slot, `key_id` ascending
 */
export function syncOrgKeyLedger(db, { keyId, pkHex, now, retiredKeys = [] }) {
  const active = keyRecord({ keyId, pkHex, createdTs: now, status: 'active' });

  for (const extra of retiredKeys) {
    if (Number(extra.key_id) === active.key_id) continue;
    const row = one(db, 'SELECT key_id, pk_hex FROM org_keys WHERE key_id = ?', Number(extra.key_id));
    if (row && row.pk_hex === extra.pk_hex) {
      // Already known (a repeated boot, or the operator kept the line). Keep whatever status it has:
      // the flip to `active`/`retired` below is decided by the ACTIVE key, not by this list.
      run(db, 'UPDATE org_keys SET src_id = ? WHERE key_id = ?', srcIdHexFor(row.pk_hex), row.key_id);
      continue;
    }
    run(
      db,
      `INSERT INTO org_keys (key_id, pk_hex, src_id, created_ts, status) VALUES (?, ?, ?, ?, 'retired')
       ON CONFLICT(key_id) DO UPDATE SET pk_hex = excluded.pk_hex, src_id = excluded.src_id,
                                         created_ts = excluded.created_ts, status = 'retired'`,
      Number(extra.key_id),
      extra.pk_hex,
      srcIdHexFor(extra.pk_hex),
      now,
    );
  }

  run(
    db,
    `INSERT INTO org_keys (key_id, pk_hex, src_id, created_ts, status) VALUES (?, ?, ?, ?, 'active')
     ON CONFLICT(key_id) DO UPDATE SET
       created_ts = CASE WHEN org_keys.pk_hex = excluded.pk_hex THEN org_keys.created_ts ELSE excluded.created_ts END,
       pk_hex = excluded.pk_hex,
       src_id = excluded.src_id,
       status = 'active'`,
    active.key_id,
    active.pk_hex,
    active.src_id,
    active.created_ts,
  );

  run(db, "UPDATE org_keys SET status = 'retired' WHERE status = 'active' AND key_id <> ?", active.key_id);

  return readOrgKeyLedger(db);
}

/** Every slot, `key_id` ascending, each one re-derived and re-validated (never trusts the columns). */
export function readOrgKeyLedger(db) {
  return Object.freeze(all(db, 'SELECT key_id, pk_hex, created_ts, status FROM org_keys ORDER BY key_id ASC').map(
    (row) => keyRecord({ keyId: row.key_id, pkHex: row.pk_hex, createdTs: row.created_ts, status: row.status }),
  ));
}

/**
 * The key table a verifier wants: `{ [key_id]: pk_hex }` including retired slots, so a frame signed
 * before a rotation still verifies (`server.mjs` uses this for BOTH the wire and its own
 * announcement history). Only `active` entries would make `GET /org/v1/announcements` show
 * `verify: {ok:false, reason:'unknown_key'}` on every pre-rotation row after a deploy.
 */
export function orgKeyMap(entries) {
  const map = {};
  for (const entry of entries) map[entry.key_id] = entry.pk_hex;
  return map;
}

/**
 * Does any served slot collide with the key a DEBUG build bundles? Returns `[]` when nothing
 * collides — which is itself meaningful: a desk that signs with the demo seed at key_id 1
 * (`docs/ops/ANNOUNCE-KEY-TRUST.md` §4 Path C) reports `collisions: []` and its id 1 IS the demo
 * key, so a debug phone needs no import at all. A real desk reports one entry naming the bundled
 * key it supersedes, and the client's rule is the same in both cases: the response wins.
 *
 * Only slots the server actually serves are considered, so this can never claim a collision for a
 * key_id nobody published.
 */
export function keyCollisions(entries) {
  const demo = DEBUG_BUNDLED_DEMO_KEY;
  const served = entries.find((entry) => entry.key_id === demo.key_id);
  if (!served || served.pk_hex === demo.pk_hex) return Object.freeze([]);
  return Object.freeze([Object.freeze({
    key_id: demo.key_id,
    conflicts_with: 'debug_bundled_demo_key',
    bundled_pk_hex: demo.pk_hex,
    bundled_src_id: demo.src_id,
    served_pk_hex: served.pk_hex,
    served_src_id: served.src_id,
    resolution: ORG_KEY_PRECEDENCE,
  })]);
}

/**
 * Refuse to emit anything that is not public key material. Called on every response body, so the
 * route cannot be edited into a leak: a `seed`, `priv*`, `secret*` or `token` field name, or a
 * field outside `ORG_KEY_FIELDS`, throws instead of shipping.
 *
 * It also refuses a body a client could MISREAD: `authoritative_key_ids` must be exactly the ids
 * present in `keys` (no extra id that nothing serves, no missing one), `precedence` must be the
 * documented token, and exactly one key must be `active`.
 */
export function assertPublicKeyShape(body) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) throw new Error('keys body must be an object');
  for (const [name, value] of Object.entries(body)) {
    if (['keys', 'server_time', 'authoritative_key_ids', 'precedence', 'collisions'].includes(name)) continue;
    throw new Error(`GET /org/v1/keys may not serve "${name}"`);
  }
  if (!Number.isInteger(body.server_time)) throw new Error('server_time must be a unix second');
  if (!Array.isArray(body.keys) || body.keys.length === 0) throw new Error('keys must be a non-empty array');
  let actives = 0;
  for (const entry of body.keys) {
    for (const name of Object.keys(entry)) {
      if (SECRET_FIELD.test(name)) throw new Error(`GET /org/v1/keys may not serve "${name}" (secret-shaped field)`);
      if (!ORG_KEY_FIELDS.includes(name)) throw new Error(`GET /org/v1/keys key field "${name}" is not public key material`);
    }
    for (const name of ORG_KEY_FIELDS) {
      if (!(name in entry)) throw new Error(`GET /org/v1/keys key entry is missing "${name}"`);
    }
    if (entry.src_id !== srcIdHexFor(entry.pk_hex)) {
      throw new Error(`key_id ${entry.key_id}: src_id does not match pk_hex (src_id must be SHA-256(pk)[0..8])`);
    }
    if (!ORG_KEY_STATUSES.includes(entry.status)) throw new Error(`key_id ${entry.key_id}: unknown status ${entry.status}`);
    if (entry.status === 'active') actives += 1;
  }
  if (actives !== 1) throw new Error(`exactly one key must be active, got ${actives}`);

  // --- the tie-break a client is told to apply must be unambiguous ---------------------------
  const servedIds = body.keys.map((entry) => entry.key_id).sort((a, b) => a - b);
  if (new Set(servedIds).size !== servedIds.length) throw new Error('a key_id may appear at most once (it IS the slot)');
  const authoritative = body.authoritative_key_ids;
  if (!Array.isArray(authoritative) || authoritative.some((id) => !Number.isInteger(id))) {
    throw new Error('authoritative_key_ids must be an array of integers');
  }
  if (authoritative.length !== servedIds.length || [...authoritative].sort((a, b) => a - b).some((id, i) => id !== servedIds[i])) {
    throw new Error(`authoritative_key_ids must name exactly the served slots [${servedIds.join(',')}]`);
  }
  if (body.precedence !== ORG_KEY_PRECEDENCE) {
    throw new Error(`precedence must be "${ORG_KEY_PRECEDENCE}" (a client cannot resolve a collision without a rule)`);
  }
  const expectedCollisions = keyCollisions(body.keys);
  if (!Array.isArray(body.collisions) || JSON.stringify(body.collisions) !== JSON.stringify(expectedCollisions)) {
    throw new Error('collisions must state the key_id 1 collision with the debug-bundled demo key, or be empty when there is none');
  }
  for (const collision of body.collisions) {
    for (const name of Object.keys(collision)) {
      if (SECRET_FIELD.test(name)) throw new Error(`GET /org/v1/keys may not serve "${name}" (secret-shaped field)`);
    }
  }
  return body;
}

/**
 * The response body. `server_time` is the SERVER's clock (the same field and reason as
 * `GET /device/v1/announcements`, spec §5.3): a phone with a wrong clock must not decide a key is
 * stale by comparing `created_ts` with its own time.
 *
 * `authoritative_key_ids` + `precedence` + `collisions` are the tie-break, and they exist because
 * of one real collision: the live desk signs with `key_id 1` and DEBUG builds bundle the demo key
 * at `key_id 1` too. A response that only carried `keys[]` would leave a client choosing between
 * "the desk" and "the constant in my bundle" with nothing on the wire to decide it.
 */
export function keysResponse({ entries, serverTime }) {
  const keys = entries.map((entry) => ({ ...entry }));
  return assertPublicKeyShape({
    keys,
    authoritative_key_ids: keys.map((entry) => entry.key_id).sort((a, b) => a - b),
    precedence: ORG_KEY_PRECEDENCE,
    collisions: keyCollisions(keys),
    server_time: Number(serverTime),
  });
}

/**
 * `cache-control` for the key response. Public key material is not a credential and is identical
 * for every client, so it is `public` and cacheable — the opposite of every other route in this
 * service (`no-store`, `sendJson`). Five minutes is short enough that a rotation reaches phones on
 * the next announcement poll (the announcement TTL is 1800 s, so a phone that refetches keys at
 * most 5 min late still verifies inside the window) and long enough that a desk's whole fleet does
 * not hit the host per frame. `must-revalidate` (not `stale-while-revalidate`) is deliberate: after
 * the max-age a cache MUST revalidate, so a rotated-away key can never be served past its lifetime
 * to hide a change — and revalidation is a byte-cheap `304` thanks to the content-derived ETag.
 */
export const KEYS_CACHE_CONTROL = 'public, max-age=300, must-revalidate';

/** Content-derived ETag: same keys -> same tag, any rotation -> a new tag. Quoted, per RFC 9110. */
export function keysEtag(payloadText) {
  return `"${crypto.createHash('sha256').update(payloadText, 'utf8').digest('hex').slice(0, 32)}"`;
}
