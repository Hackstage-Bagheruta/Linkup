/**
 * ORG-BACKEND (d2fa3447): SQLite (WAL) storage for the organizer backend.
 *
 * Zero npm dependencies: `node:sqlite` (built into Node >= 22.5, experimental but present on the
 * LTS we ship) plus `node:crypto`. Storage path is configurable; tests use ':memory:'.
 *
 * Reports are LOW-6 frames: the row keeps the frame's own 1e-6 lat/lon (the wire value, inside the
 * festival bbox) and the raw frame hex, so the desk and the frame feed never disagree. There is no
 * free text column anywhere and no user identity beyond the anonymous per-install key.
 */

import { DatabaseSync } from 'node:sqlite';
import fs from 'node:fs';
import path from 'node:path';

const SCHEMA = `
CREATE TABLE IF NOT EXISTS devices (
  install_pk   TEXT PRIMARY KEY,          -- 64 lowercase hex (Ed25519 install public key)
  pubkey_hex   TEXT NOT NULL,
  created_at   INTEGER NOT NULL,
  last_seen    INTEGER
);

CREATE TABLE IF NOT EXISTS device_tokens (
  token_hash   TEXT PRIMARY KEY,          -- sha256(bearer token), hex
  install_pk   TEXT NOT NULL,
  created_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  revoked      INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS org_users (
  username     TEXT PRIMARY KEY,
  role         TEXT NOT NULL CHECK (role IN ('organizer','lead')),
  pw_salt      TEXT NOT NULL,
  pw_scrypt    TEXT NOT NULL,             -- scrypt(password, salt) hex
  created_at   INTEGER NOT NULL,
  disabled     INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS org_tokens (
  token_hash   TEXT PRIMARY KEY,
  username     TEXT NOT NULL,
  created_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  revoked      INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS reports (
  id           TEXT PRIMARY KEY,          -- 16 lowercase hex
  category     INTEGER NOT NULL,
  lat_e6       INTEGER NOT NULL,          -- the phone's own fix, LOW-6 1e-6 degrees
  lon_e6       INTEGER NOT NULL,
  frame_hex    TEXT,                      -- the exact LOW-6 REPORT frame the phone built
  created_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  reporter     TEXT NOT NULL,             -- install_pk of the reporter (anonymous install key)
  resolved_at  INTEGER,
  resolved_by  TEXT,
  resolution_status TEXT,               -- 'resolved' | 'dismissed'
  resolution_frame TEXT                 -- signed LOW-6 RESOLVE frame (hex) once resolved
);
CREATE INDEX IF NOT EXISTS reports_reporter_ts ON reports(reporter, created_at);

CREATE TABLE IF NOT EXISTS votes (
  report_id    TEXT NOT NULL,
  voter        TEXT NOT NULL,             -- install_pk of the voter
  yes          INTEGER NOT NULL CHECK (yes IN (0,1)),
  created_at   INTEGER NOT NULL,
  pending      INTEGER NOT NULL DEFAULT 0, -- 1 = the vote arrived before its report
  PRIMARY KEY (report_id, voter)
);
CREATE INDEX IF NOT EXISTS votes_report ON votes(report_id);

CREATE TABLE IF NOT EXISTS announcements (
  id           TEXT PRIMARY KEY,          -- msg_id of the signed frame (hex)
  kind         TEXT NOT NULL,             -- 'alert' | 'stage_update'
  frame_hex    TEXT NOT NULL,             -- the exact signed BCAST
  title        TEXT,
  body         TEXT,
  priority     INTEGER,
  audience     TEXT NOT NULL,             -- JSON {"kind":"all"|"zones","zone_ids":[...]}
  created_at   INTEGER NOT NULL,
  expires_ts   INTEGER,
  created_by   TEXT NOT NULL
);

-- Bundled MAP-v1 POIs (fixtures/map/heat_zones.json) plus the desk's live temp status.
CREATE TABLE IF NOT EXISTS poi_status (
  poi_id       TEXT PRIMARY KEY,
  status       TEXT NOT NULL CHECK (status IN ('open','busy','closed','moved')),
  updated_at   INTEGER NOT NULL,
  updated_by   TEXT NOT NULL
);

-- ORG-KEYS (announcement key distribution): the organizer PUBLIC key ring served by
-- GET /org/v1/keys. PUBLIC material only — there is no seed column and no private key column, and
-- there never may be one (server/org/keys.mjs assertPublicKeyShape fails the response if a
-- secret-shaped field appears). One row per key_id: the id IS the slot (SPEC §3, 1..8), so a
-- re-keyed slot replaces its pk_hex while a rotation to a DIFFERENT id keeps the old row as
-- 'retired', which is what lets a frame signed before the rotation still verify.
CREATE TABLE IF NOT EXISTS org_keys (
  key_id       INTEGER PRIMARY KEY CHECK (key_id BETWEEN 1 AND 8),
  pk_hex       TEXT NOT NULL,             -- 64 lowercase hex, Ed25519 PUBLIC key
  src_id       TEXT NOT NULL,             -- SHA-256(pk_hex)[0..8] hex, derived, never hand-written
  created_ts   INTEGER NOT NULL,          -- unix second this pk started being served
  status       TEXT NOT NULL CHECK (status IN ('active','retired'))
);

CREATE TABLE IF NOT EXISTS audit (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  ts           INTEGER NOT NULL,
  actor        TEXT NOT NULL,
  action       TEXT NOT NULL,
  target       TEXT
);
`;

/**
 * @param {string} dbPath file path, or ':memory:'
 * @returns {{db: DatabaseSync, path: string, close: () => void, checkpoint: () => void}}
 */
export function openDb(dbPath = ':memory:') {
  if (dbPath !== ':memory:') {
    fs.mkdirSync(path.dirname(path.resolve(dbPath)), { recursive: true });
  }
  const db = new DatabaseSync(dbPath);
  // WAL for a real file; ':memory:' does not support WAL and does not need it.
  db.exec('PRAGMA busy_timeout = 5000');
  if (dbPath !== ':memory:') db.exec('PRAGMA journal_mode = WAL');
  db.exec('PRAGMA foreign_keys = ON');
  db.exec(SCHEMA);

  return {
    db,
    path: dbPath,
    close: () => {
      try {
        db.close();
      } catch {
        /* already closed */
      }
    },
    /** Flush WAL into the main file (used by tests and by a clean shutdown). */
    checkpoint: () => {
      if (dbPath !== ':memory:') db.exec('PRAGMA wal_checkpoint(TRUNCATE)');
    },
  };
}

/** Small helpers so callers never build SQL strings from user input. */
export function one(db, sql, ...params) {
  return db.prepare(sql).get(...params) ?? null;
}

export function all(db, sql, ...params) {
  return db.prepare(sql).all(...params);
}

export function run(db, sql, ...params) {
  return db.prepare(sql).run(...params);
}
