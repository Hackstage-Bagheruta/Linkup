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
  voter        TEXT NOT NULL,             -- LOW-6 voter src_id (anonymous voter key)
  install_pk   TEXT,                      -- the enrolled device that carried the vote (BUGHUNT-4)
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

CREATE TABLE IF NOT EXISTS audit (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  ts           INTEGER NOT NULL,
  actor        TEXT NOT NULL,
  action       TEXT NOT NULL,
  target       TEXT
);
`;

/**
 * In-place migrations for databases created by an earlier build. `CREATE TABLE IF NOT EXISTS`
 * never adds a column, so a pre-BUGHUNT-4 file keeps a `votes` table without `install_pk` and
 * the per-device vote rule would fail with "no such column".
 */
function migrate(db) {
  const columns = new Set(db.prepare('PRAGMA table_info(votes)').all().map((c) => c.name));
  if (!columns.has('install_pk')) {
    db.exec('ALTER TABLE votes ADD COLUMN install_pk TEXT');
  }
  db.exec('CREATE INDEX IF NOT EXISTS votes_install ON votes(report_id, install_pk)');
}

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
  migrate(db);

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
