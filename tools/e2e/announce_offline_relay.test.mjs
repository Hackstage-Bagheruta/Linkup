#!/usr/bin/env node
/**
 * ANNOUNCE-OFFLINE-RELAY (task 7ae700aa, P0): an announcement fetched over the internet by ONE phone must reach
 * phones with NO internet over our BLE relay, and must still verify there.
 *
 * This is the seam nothing covered. Each half was already tested on its own — the desk signs and serves
 * (`server/org/*.test.mjs`), the ingest verifies and dedupes (`core/announce/ingest.test.mjs`), each phone holds a
 * frame whose key it lacks (`OrganizerFrameKeyWaitlist`, `PendingAnnouncementWaitlist`) — but nobody had ever run
 * the chain that a festival actually depends on:
 *
 *     desk ──HTTPS──> phone A ──BLE──> phone B (airplane mode, never fetched anything) ──BLE──> phone C
 *
 * So this test boots the REAL organizer backend in-process (`createOrgServer`, on loopback, `:memory:`), publishes
 * a REAL desk-signed announcement through `POST /org/v1/announcements`, has phone A fetch it over REAL HTTP from
 * `GET /org/v1/keys` + `GET /device/v1/announcements`, and then cuts the network off for every other phone: they
 * have no `fetch` at all, and the test counts their HTTP calls to prove they never made one.
 *
 * The rule the whole file is built around: **an unverified announcement is never displayed.** A phone with no key
 * holds the frame and re-verifies it when the key arrives by the documented offline path (the QR/paste import that
 * `docs/ops/ANNOUNCE-KEY-TRUST.md` calls Path A). Holding is the correct outcome, displaying early is the bug.
 *
 * Nothing here is a second implementation of the phone: the frame plumbing is `core/announce/ingest.mjs`, the
 * signing is the desk's own `server/org/announce.mjs`, and the verification is the shared decoder in
 * `core/reports/report.mjs`. The `Phone` class below is only the transport bookkeeping the two apps do in
 * `RelayEngine` (queue what verifies, hand it to the radio) — see `docs/ops/ANNOUNCE-OFFLINE-RELAY.md`.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { createOrgServer } from '../../server/org/server.mjs';
import { AnnouncementIngest, INGEST_LIMITS, INGEST_OUTCOME, INGEST_PATH } from '../../core/announce/ingest.mjs';
import { keyFromSeed, srcIdFor } from '../../core/reports/report.mjs';
import { verifyAnnouncementFrame } from '../../server/org/announce.mjs';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');

/** The repo's public TEST-ONLY desk key (`fixtures/org/desk_key.debug.json`): seed published on purpose. */
const DESK = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'fixtures/org/desk_key.debug.json'), 'utf8')).test_key;
const DESK_KEY_ID = DESK.key_id; // 7 — 1..8 is the §7.2 table, and a fixture key may not take slot 1
const DESK_PK_HEX = DESK.pk_hex;
const DESK_SRC_ID = DESK.src_id_hex;
const DESK_TOKEN = 'e2e-desk-token-7ae700aa';

const ENROLL_DOMAIN = 'linkup-org-enroll-v1';

// ---------------------------------------------------------------------------------------------
// The desk: the real organizer backend, in-process, on loopback, with an in-memory database
// ---------------------------------------------------------------------------------------------

/** The only thing the server asks of the heat upstream on these routes is `status()` (`/org/v1/health`). */
const STUB_HEAT = {
  status: () => ({ ok: null, kind: 'stub', error: null, at: null }),
  get: async () => ({ ok: false, reason: 'stub' }),
};

async function startDesk() {
  const desk = createOrgServer({
    host: '127.0.0.1',
    port: 0, // ephemeral: never collides with a desk already running on this host
    dbPath: ':memory:',
    signingSeedHex: DESK.seed_hex,
    signingKeyId: DESK_KEY_ID,
    deskToken: DESK_TOKEN,
    heatProxy: STUB_HEAT,
    heatZonesPath: path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
    log: () => {},
  });
  await desk.start();
  const { port } = desk.server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    close: () =>
      new Promise((resolve) => {
        desk.server.close(() => resolve(desk.close()));
        desk.server.closeAllConnections?.();
      }),
  };
}

/** `POST /org/v1/announcements` as the desk does it, then `GET` it back the way a phone would. */
async function publishAlert(baseUrl, text, { ttlSec } = {}) {
  const body = { kind: 'alert', text };
  if (ttlSec !== undefined) body.ttl_sec = ttlSec;
  const res = await fetch(`${baseUrl}/org/v1/announcements`, {
    method: 'POST',
    headers: { authorization: `Bearer ${DESK_TOKEN}`, 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
  const published = await res.json();
  assert.ok(res.status === 200 || res.status === 201, `desk refused the announcement: ${JSON.stringify(published)}`);
  return published;
}

// ---------------------------------------------------------------------------------------------
// A phone: the transport bookkeeping the two apps do around `AnnouncementIngest`
// ---------------------------------------------------------------------------------------------

const NETWORK_DOWN = 'network_down';

class Phone {
  /**
   * @param {object} options
   * @param {string} options.label diagnostics only
   * @param {string} options.ownId this phone's 8-byte `user_id` hex (hop trace / `src_id` checks)
   * @param {boolean} [options.online] false = no network at all (airplane mode)
   * @param {Record<number,string>} [options.orgKeys] organizer keys it already had before anything arrived
   */
  constructor({ label, ownId, online = true, orgKeys = {} }) {
    this.label = label;
    this.ownId = ownId;
    this.online = online;
    /** Unix seconds added to the wall clock, so a test can walk past a TTL. */
    this.clockSkewSec = 0;
    this.ingest = new AnnouncementIngest({
      orgKeys,
      ownId,
      now: () => Math.floor(Date.now() / 1000) + this.clockSkewSec,
    });
    /** The relay queue: frames this phone has queued and not yet transmitted (§6.2 outbound). */
    this.outbox = [];
    /** Every announcement that left the hold-and-re-verify path as verified. */
    this.reverified = [];
    /** Network accounting: the offline phones must end at 0. */
    this.httpCalls = 0;
    /** A synthetic install key: §5.0 says the bearer IS the install pubkey, so an HTTP phone needs one. */
    const { privateKey, publicKey } = keyFromSeed(crypto.randomBytes(32).toString('hex'));
    this.installPrivateKey = privateKey;
    this.installPkHex = Buffer.from(publicKey).toString('hex');
  }

  // ---- display -------------------------------------------------------------------------------

  /** What the UI would render: only frames that verified. A held frame is not here, by construction. */
  get displayed() {
    return this.ingest.announcements();
  }

  get displayedTexts() {
    return this.displayed.map((a) => a.text);
  }

  // ---- the network (absent on an offline phone) ----------------------------------------------

  async #http(url, init) {
    this.httpCalls += 1;
    if (!this.online) throw new Error(NETWORK_DOWN);
    return fetch(url, init);
  }

  /** `POST /device/v1/enroll` (§5.0): the 56-byte preimage, signed by the install key itself. */
  async enroll(baseUrl) {
    const ts = Math.floor(Date.now() / 1000);
    const preimage = Buffer.concat([
      Buffer.from(ENROLL_DOMAIN, 'ascii'),
      (() => {
        const b = Buffer.alloc(4);
        b.writeUInt32BE(ts);
        return b;
      })(),
      Buffer.from(this.installPkHex, 'hex'),
    ]);
    const res = await this.#http(`${baseUrl}/device/v1/enroll`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        install_pubkey: this.installPkHex,
        ts,
        sig: crypto.sign(null, preimage, this.installPrivateKey).toString('hex'),
      }),
    });
    assert.ok(res.status === 200 || res.status === 201, `enroll failed: ${res.status}`);
  }

  /**
   * `GET /org/v1/keys` → the organizer key table (`OrgKeysFetcher` / `OrganizerKeysClient`).
   *
   * Read row by row, like both clients: an unusable row costs only itself. Nothing here produces announcement
   * text — keys only ever widen what `verifyBroadcast` can check.
   */
  async fetchOrgKeys(baseUrl) {
    const res = await this.#http(`${baseUrl}/org/v1/keys`, { headers: { accept: 'application/json' } });
    assert.equal(res.status, 200);
    const body = await res.json();
    let admitted = 0;
    for (const row of body.keys ?? []) {
      const pkHex = row.pk_hex ?? row.pk;
      const keyId = row.key_id;
      if (!Number.isInteger(keyId) || keyId < 1 || keyId > 8) continue;
      if (typeof pkHex !== 'string' || !/^[0-9a-f]{64}$/.test(pkHex)) continue;
      // §7.1: when the row carries `src_id` it must be SHA-256(pk)[0..8], exactly the binding a frame check uses.
      if (row.src_id && row.src_id !== srcIdFor(Buffer.from(pkHex, 'hex')).toString('hex')) continue;
      const applied = this.ingest.addOrgKey(keyId, pkHex);
      if (applied.added) admitted += 1;
      this.reverified.push(...applied.reverified);
      this.outbox.push(...applied.relayed);
    }
    return { admitted, body };
  }

  /** `GET /device/v1/announcements` → `frame_hex` per row → the ordinary ingest, path `http`. */
  async fetchAnnouncements(baseUrl, { since = 0 } = {}) {
    const res = await this.#http(`${baseUrl}/device/v1/announcements?since=${since}`, {
      headers: { authorization: `Bearer ${this.installPkHex}`, accept: 'application/json' },
    });
    assert.equal(res.status, 200, `announcements feed refused this install: ${res.status}`);
    const body = await res.json();
    const results = [];
    for (const row of body.announcements ?? []) {
      const result = this.ingest.ingest(row.frame_hex, { path: INGEST_PATH.HTTP, row });
      if (result.relayedFrameHex) this.outbox.push(result.relayedFrameHex);
      results.push(result);
    }
    return { results, body };
  }

  // ---- the radio (always available, even in airplane mode) -----------------------------------

  /** BLE receive: the frame as the radio hands it over. */
  radioReceive(frameHex, { peerId = null } = {}) {
    const result = this.ingest.ingest(frameHex, { path: INGEST_PATH.BLE, peerId });
    if (result.relayedFrameHex) this.outbox.push(result.relayedFrameHex);
    return result;
  }

  /** Transmit everything queued to `peer`. Returns how many frames went out. */
  transmitTo(peer) {
    const frames = this.outbox;
    this.outbox = [];
    for (const frameHex of frames) peer.radioReceive(frameHex, { peerId: this.ownId });
    return frames.length;
  }

  /** The offline key path (`ANNOUNCE-KEY-TRUST.md` Path A): the QR/paste import. No network involved. */
  importKeyOffline(keyId, pkHex) {
    const applied = this.ingest.addOrgKey(keyId, pkHex);
    this.reverified.push(...applied.reverified);
    // A frame that was held is now verified — so it is also now something this phone can put on the air. The
    // engines do this implicitly (`onReceiveRaw` / `handleIncomingRawFrame` enqueue); here it is explicit.
    this.outbox.push(...applied.relayed);
    return applied;
  }
}

const A = 'a1a1a1a1a1a1a1a1';
const B = 'b2b2b2b2b2b2b2b2';
const C = 'c3c3c3c3c3c3c3c3';

const withDesk = (name, fn) =>
  test(name, async (t) => {
    const desk = await startDesk();
    t.after(() => desk.close());
    await fn(desk);
  });

// ---------------------------------------------------------------------------------------------
// 1. The chain a festival depends on
// ---------------------------------------------------------------------------------------------

withDesk('a phone with internet fetches an announcement; an offline phone with no key HOLDS it, then verifies it', async (desk) => {
  const text = 'Gates open at 18:00 — use the north entrance';
  await publishAlert(desk.baseUrl, text, { ttlSec: 600 });

  // Phone A: the one phone with a working connection. Keys first, then the feed (both real HTTP).
  const phoneA = new Phone({ label: 'A (internet)', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  const keys = await phoneA.fetchOrgKeys(desk.baseUrl);
  assert.equal(keys.admitted, 1, 'the desk serves exactly the key it signs with (GET /org/v1/keys)');
  assert.deepEqual(keys.body.keys.map((k) => [k.key_id, k.pk_hex]), [[DESK_KEY_ID, DESK_PK_HEX]]);

  const fetched = await phoneA.fetchAnnouncements(desk.baseUrl);
  assert.equal(fetched.results.length, 1);
  assert.equal(fetched.results[0].outcome, INGEST_OUTCOME.DELIVER, 'the relocated row must agree with its frame');
  assert.deepEqual(phoneA.displayedTexts, [text]);

  // The real desk row also passed `rowMismatch` — msg_id/created_at/ttl/key_id/kind all agree with the frame.
  assert.equal(fetched.body.announcements[0].frame_hex, phoneA.displayed[0].frameHex);

  // Phone C: airplane mode, and it has never fetched anything — no org keys either.
  const phoneC = new Phone({ label: 'C (airplane mode, no keys)', ownId: C, online: false });
  assert.equal(phoneC.ingest.orgKeyIds().length, 0, 'C starts knowing no organizer key at all');

  // A re-broadcasts what it fetched. This is the link the P0 was about.
  assert.equal(phoneA.outbox.length, 1, 'a FETCHED announcement must be queued for the radio (ANNOUNCE-OFFLINE-RELAY)');
  phoneA.transmitTo(phoneC);

  // C cannot verify it: held, not displayed. This is the correct outcome, not a failure.
  assert.equal(phoneC.displayed.length, 0, 'an unverified announcement is NEVER displayed');
  assert.equal(phoneC.ingest.pendingCount(), 1, 'it is held for the key instead');
  assert.equal(phoneC.httpCalls, 0, 'C never touched the network');

  // The operator adds the desk key by the offline path (QR/paste) — the same key A fetched.
  const applied = phoneC.importKeyOffline(DESK_KEY_ID, DESK_PK_HEX);
  assert.equal(applied.added, true);
  assert.equal(applied.reverified.length, 1, 'the held announcement is re-verified the moment the key arrives');

  // Now C shows the desk's announcement — the same bytes A fetched, not a re-serialisation.
  assert.deepEqual(phoneC.displayedTexts, [text]);
  const onC = phoneC.displayed[0];
  const onA = phoneA.displayed[0];
  assert.equal(onC.msgId, onA.msgId);
  // "Identical" means the bytes the SIGNATURE covers (§7.1: header with hop_count forced to 0, then payload).
  // The hop header is the one thing a relay is allowed to rewrite, and it did: hop_count 0 -> 1 plus A's trace.
  const signedPart = (frameHex) => {
    const f = Buffer.from(frameHex, 'hex');
    const hop = f[3];
    const payloadLen = f.readUInt16BE(36);
    const header = Buffer.from(f.subarray(0, 38));
    header[3] = 0; // exactly what `signedBytes` does
    return Buffer.concat([header, f.subarray(38 + 8 * hop, 38 + 8 * hop + payloadLen)]).toString('hex');
  };
  assert.equal(signedPart(onC.frameHex), signedPart(onA.frameHex), 'the signed bytes are identical end to end');
  assert.equal(Buffer.from(onA.frameHex, 'hex')[3], 0, 'A received the desk row at hop 0');
  assert.equal(onC.srcId, DESK_SRC_ID, "the desk's src_id, never the relay's");
  assert.equal(onC.hopCount, 1, 'C received A\u2019s re-broadcast: one hop');
  assert.equal(onC.expiresAt, onA.expiresAt, 'a relay cannot extend or shorten the lifetime');
  assert.equal(onC.peerId, A, 'A is recorded as the courier and nothing more');

  // And the relayed bytes still pass the DESK's own verifier — the signature survived the hop.
  const claim = verifyAnnouncementFrame(onC.frameHex, { [DESK_KEY_ID]: DESK_PK_HEX });
  assert.equal(claim.ok, true);
  assert.equal(claim.text, text);
});

withDesk('the offline phone keeps holding while no key exists, and never displays meanwhile', async (desk) => {
  await publishAlert(desk.baseUrl, 'Main Stage starts in 10 minutes', { ttlSec: 600 });

  const phoneA = new Phone({ label: 'A', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  await phoneA.fetchAnnouncements(desk.baseUrl);

  const phoneB = new Phone({ label: 'B (airplane mode)', ownId: B, online: false });
  phoneA.transmitTo(phoneB);
  // The same announcement arriving twice more (A re-announcing, a peer echo) is still one wait.
  phoneA.radioReceive(phoneA.displayed[0].frameHex, { peerId: C });
  phoneA.transmitTo(phoneB);

  assert.equal(phoneB.displayed.length, 0, 'still nothing shown: the key has not arrived');
  assert.equal(phoneB.ingest.pendingCount(), 1, 'one wait for one msg_id, not one per copy');

  // A peer also hands over a frame it forged (one byte of the desk's signature flipped). With NO key in the table
  // the phone cannot tell the two apart at all: §7.1 looks the key up BEFORE it checks the signature, so both
  // come back `unknown_key` and both are held. That is the honest consequence of the key-first order — and it is
  // harmless, because holding is invisible and the wait ends in verification, never in trust:
  const forged = Buffer.from(phoneA.displayed[0].frameHex, 'hex');
  forged[forged.length - 1] ^= 0xff;
  const alsoHeld = phoneB.radioReceive(forged.toString('hex'));
  assert.equal(alsoHeld.outcome, INGEST_OUTCOME.PENDING, 'without the key a forgery is indistinguishable — so held');
  assert.equal(phoneB.displayed.length, 0, 'and still never displayed');
  assert.equal(phoneB.ingest.pendingCount(), 2, 'two distinct byte strings wait; dedupe is by bytes here');

  // The key arrives: the genuine frame is verified and shown, the forgery is refused. One wait ended in
  // verification, the other in a refusal — neither in trust.
  const applied = phoneB.importKeyOffline(DESK_KEY_ID, DESK_PK_HEX);
  assert.equal(applied.reverified.length, 1);
  assert.equal(applied.refused.length, 1);
  assert.equal(applied.refused[0].reason, 'signature');
  assert.deepEqual(phoneB.displayedTexts, ['Main Stage starts in 10 minutes']);
  assert.equal(phoneB.ingest.pendingCount(), 0);
});

withDesk('a held announcement dies with its own TTL: a late key verifies nothing and shows nothing', async (desk) => {
  await publishAlert(desk.baseUrl, 'Bridge closed', { ttlSec: 60 });

  const phoneA = new Phone({ label: 'A', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  await phoneA.fetchAnnouncements(desk.baseUrl);

  const phoneB = new Phone({ label: 'B', ownId: B, online: false });
  phoneA.transmitTo(phoneB);
  assert.equal(phoneB.ingest.pendingCount(), 1);

  // The operator finds the key, but an hour later. The wait must not resurrect a dead announcement.
  phoneB.clockSkewSec = 3600;
  const applied = phoneB.importKeyOffline(DESK_KEY_ID, DESK_PK_HEX);
  assert.equal(applied.reverified.length, 0);
  assert.equal(applied.refused.length, 1);
  assert.equal(applied.refused[0].reason, 'expired');
  assert.equal(phoneB.displayed.length, 0);
});

// ---------------------------------------------------------------------------------------------
// 2. The 3-phone chain, and the delivery reality nobody documents
// ---------------------------------------------------------------------------------------------

withDesk('A (internet) → B → C: the announcement crosses two hops and both offline phones show it once', async (desk) => {
  const text = 'Water point open at the north gate';
  await publishAlert(desk.baseUrl, text, { ttlSec: 600 });

  const phoneA = new Phone({ label: 'A', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  await phoneA.fetchAnnouncements(desk.baseUrl);

  // B and C are both offline. B has the key (an operator imported it earlier from the same QR).
  const phoneB = new Phone({ label: 'B', ownId: B, online: false });
  phoneB.importKeyOffline(DESK_KEY_ID, DESK_PK_HEX);
  const phoneC = new Phone({ label: 'C', ownId: C, online: false, orgKeys: { [DESK_KEY_ID]: DESK_PK_HEX } });

  phoneA.transmitTo(phoneB); // A → B
  assert.deepEqual(phoneB.displayedTexts, [text], 'B verifies on arrival: it has the key');
  assert.equal(phoneB.displayed[0].hopCount, 1);

  phoneB.transmitTo(phoneC); // B → C
  assert.deepEqual(phoneC.displayedTexts, [text], 'C verifies too, two hops from the desk');
  assert.equal(phoneC.displayed[0].hopCount, 2);
  assert.equal(phoneC.displayed[0].msgId, phoneB.displayed[0].msgId);
  // Both offline phones saw the SAME signed payload; only hop_count/hop_trace differ.
  const payloadOf = (frameHex) => {
    const f = Buffer.from(frameHex, 'hex');
    const hop = f[3];
    const payloadLen = f.readUInt16BE(36);
    return f.subarray(38 + 8 * hop, 38 + 8 * hop + payloadLen).toString('hex');
  };
  assert.equal(payloadOf(phoneC.displayed[0].frameHex), payloadOf(phoneA.displayed[0].frameHex));
  assert.equal(verifyAnnouncementFrame(phoneC.displayed[0].frameHex, { [DESK_KEY_ID]: DESK_PK_HEX }).ok, true);

  // A's copy arriving again at C (B echoing, or A in range) is a duplicate: still one row on screen.
  phoneA.transmitTo(phoneC);
  assert.equal(phoneC.displayed.length, 1);
  assert.equal(phoneC.httpCalls, 0);
});

withDesk('a middle phone WITHOUT the key cannot pass the announcement on (documented delivery reality)', async (desk) => {
  await publishAlert(desk.baseUrl, 'Stage change: Signal Coast at 21:00', { ttlSec: 600 });

  const phoneA = new Phone({ label: 'A', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  await phoneA.fetchAnnouncements(desk.baseUrl);

  const phoneB = new Phone({ label: 'B (no key)', ownId: B, online: false });
  const phoneC = new Phone({ label: 'C', ownId: C, online: false, orgKeys: { [DESK_KEY_ID]: DESK_PK_HEX } });

  phoneA.transmitTo(phoneB);
  assert.equal(phoneB.displayed.length, 0);
  assert.equal(phoneB.ingest.pendingCount(), 1);
  // B holds the frame, so it has nothing verified to queue, so it transmits nothing: C hears nothing from B.
  assert.equal(phoneB.outbox.length, 0, 'an unverified frame is not re-broadcast by a phone that cannot judge it');
  assert.equal(phoneB.transmitTo(phoneC), 0);
  assert.equal(phoneC.displayed.length, 0, 'C is out of range of A and gets nothing');

  // The moment B gets the key, its held frame verifies AND is queued: one import restores the whole chain.
  phoneB.importKeyOffline(DESK_KEY_ID, DESK_PK_HEX);
  assert.equal(phoneB.displayed.length, 1);
  phoneB.transmitTo(phoneC);
  assert.equal(phoneC.displayed.length, 1, 'the chain comes back to life without anyone fetching anything');
});

// ---------------------------------------------------------------------------------------------
// 3. Negatives: nothing about "offline" may widen trust
// ---------------------------------------------------------------------------------------------

withDesk('offline does not mean gullible: a peer-forged frame is dropped by the offline phone too', async (desk) => {
  await publishAlert(desk.baseUrl, 'Real desk alert', { ttlSec: 600 });

  const phoneA = new Phone({ label: 'A', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  await phoneA.fetchAnnouncements(desk.baseUrl);

  const phoneC = new Phone({ label: 'C', ownId: C, online: false, orgKeys: { [DESK_KEY_ID]: DESK_PK_HEX } });

  // A peer that never had the key signs its own "announcement" claiming the desk's key_id.
  const relayed = Buffer.from(phoneA.outbox[0], 'hex');
  const forgedForPeer = Buffer.from(relayed);
  forgedForPeer.write(B, 38, 'hex'); // hop trace says it came from B…
  const forged = phoneC.radioReceive(forgedForPeer.toString('hex'), { peerId: B });
  assert.equal(forged.outcome, INGEST_OUTCOME.DELIVER, 'that one is the genuine frame, relayed by B');

  // …while B's own forgery (payload rewritten) is refused by name.
  const tampered = Buffer.from(relayed);
  tampered[38 + 8 * 1 + 2] ^= 0x20; // one byte of the ALERT body (header 38 + trace 8, then key_id, kind, body)
  const result = phoneC.radioReceive(tampered.toString('hex'), { peerId: B });
  assert.equal(result.outcome, INGEST_OUTCOME.DROP);
  assert.equal(result.reason, 'signature');
  assert.deepEqual(phoneC.displayedTexts, ['Real desk alert'], 'only the genuine text is on screen');
});

withDesk('the offline phone displays the desk text, never a row text a proxy could have written', async (desk) => {
  const text = 'Real text from the signed frame';
  await publishAlert(desk.baseUrl, text, { ttlSec: 600 });

  const phoneA = new Phone({ label: 'A', ownId: A });
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  const { body } = await phoneA.fetchAnnouncements(desk.baseUrl);

  const phoneC = new Phone({ label: 'C', ownId: C, online: false });
  phoneA.transmitTo(phoneC);
  phoneC.importKeyOffline(DESK_KEY_ID, DESK_PK_HEX);

  assert.deepEqual(phoneC.displayedTexts, [text]);
  // The row the desk served carries `title`/`body` derived from the same frame; the displayed text is the frame's.
  const row = body.announcements[0];
  assert.equal(row.text, text);
  assert.equal(phoneC.displayed[0].text, row.text);
});

// ---------------------------------------------------------------------------------------------
// 4. The invariant, stated once
// ---------------------------------------------------------------------------------------------

withDesk('across the whole run, no phone ever displayed an announcement it did not verify', async (desk) => {
  await publishAlert(desk.baseUrl, 'Invariant check', { ttlSec: 600 });

  const phones = [
    new Phone({ label: 'A', ownId: A }),
    new Phone({ label: 'B', ownId: B, online: false }),
    new Phone({ label: 'C', ownId: C, online: false }),
  ];
  const [phoneA, phoneB, phoneC] = phones;
  await phoneA.enroll(desk.baseUrl);
  await phoneA.fetchOrgKeys(desk.baseUrl);
  await phoneA.fetchAnnouncements(desk.baseUrl);
  phoneA.transmitTo(phoneB);
  phoneB.transmitTo(phoneC);
  phoneC.transmitTo(phoneA);

  for (const phone of phones) {
    for (const shown of phone.displayed) {
      const claim = verifyAnnouncementFrame(shown.frameHex, { [DESK_KEY_ID]: DESK_PK_HEX });
      assert.equal(claim.ok, true, `${phone.label} displayed a frame that does not verify`);
      assert.equal(shown.text, claim.text);
      assert.ok(claim.createdAt + claim.ttlSec >= new Date(nowSec() * 1000).getTime() / 1000 - 1);
    }
    if (!phone.online) assert.equal(phone.httpCalls, 0, `${phone.label} is offline by construction`);
  }
  // B and C displayed nothing (no key), A displayed it, and nobody displayed anything twice.
  assert.equal(phoneA.displayed.length, 1);
  assert.equal(phoneB.displayed.length, 0);
  assert.equal(phoneC.displayed.length, 0);
  assert.equal(phoneB.ingest.pendingCount(), 1);
  assert.equal(INGEST_LIMITS.maxHopsLimit, 2);
});

function nowSec() {
  return Math.floor(Date.now() / 1000);
}
