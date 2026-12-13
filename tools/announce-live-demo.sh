#!/usr/bin/env bash
# ANNOUNCE-E2E live demo (task f02f3945) — the desk half and the device half of one announcement.
#
# WHAT A HUMAN SEES: an operator publishes an announcement on the organizer desk, and then a DEVICE
# token — a throwaway install key, exactly the bearer a phone enrols — fetches the feed and decodes the
# announcement out of the signed frame. The text the device prints is the text the desk published, byte
# for byte, or this script exits 1.
#
# This is the live, human-driven cousin of the automated proof in
# `server/org/announce.e2e.test.mjs` (`node --test server/org/announce.e2e.test.mjs`), which is what
# asserts ?since=, zone scoping and tamper rejection. This script only shows the frame is FETCHABLE by a
# device token on the real deployment.
#
# WHY A BROWSER USER-AGENT: the live desk sits behind Cloudflare, which answers a plain client with
#   HTTPError 403 b'error code: 1010'
# (docs/ops/ORG-DESK-QA.md §"Host"). `curl` with a browser UA is served; `python3 urllib` from this host
# is not. The UA below is the one that QA run used.
#
# WHY THE ORIGIN IS NEVER DEFAULTED: this script PUBLISHES an announcement (a real row the desk and every
# phone will see) and enrols an install. A zero-argument run that guessed `https://linkup.zuik.us.to`
# would write to the live festival organizer — the exact hazard `tools/org_device_roundtrip_guard.test.mjs`
# pins for `tools/e2e/org_device_roundtrip.mjs`. The origin is named per run, or nothing happens.
#
# USAGE
#   bash tools/announce-live-demo.sh https://linkup.zuik.us.to            # publish, then fetch by device
#   bash tools/announce-live-demo.sh https://linkup.zuik.us.to --no-publish   # fetch the newest one only
#   bash tools/announce-live-demo.sh http://127.0.0.1:8788                # a local org server
#
# Everything is overridable by environment: DESK_USER, DESK_PASS (REQUIRED - the live credential is not in
# this repo; see docs/ops/ORG-DESK-QA.md), TEXT (the announcement body, <=200 UTF-8 bytes), UA.
#
# THE SAME THING AS ONE PASTE-ABLE LINE (origin typed explicitly, no script on disk):
#
#   H=https://linkup.zuik.us.to; UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
#   TOK=$(curl -sS -A "$UA" -X POST "$H/org/v1/session" -H 'content-type: application/json' \
#         -d "{\"user\":\"mara.desk\",\"pass\":\"$DESK_PASS\"}" | node -pe 'JSON.parse(require("fs").readFileSync(0,"utf8")).token')
#   ID=$(curl -sS -A "$UA" -X POST "$H/org/v1/announcements" -H "authorization: Bearer $TOK" \
#         -H 'content-type: application/json' -d '{"kind":"alert","text":"ANNOUNCE-E2E demo: gate 4 is open"}' \
#         | tee /dev/stderr | node -pe 'JSON.parse(require("fs").readFileSync(0,"utf8")).id')
#   K=$(node -e 'const c=require("crypto"),s=c.randomBytes(32),k=c.createPrivateKey({key:Buffer.concat([Buffer.from("302e020100300506032b657004220420","hex"),s]),format:"der",type:"pkcs8"}),pk=c.createPublicKey(k).export({format:"der",type:"spki"}).subarray(12);console.log(pk.toString("hex")+" "+c.sign(null,Buffer.concat([Buffer.from("linkup-device-enroll-v1","ascii"),pk]),k).toString("hex"))')
#   DEV=$(curl -sS -A "$UA" -X POST "$H/device/v1/enroll" -H 'content-type: application/json' \
#         -d "{\"install_pubkey\":\"${K% *}\",\"sig\":\"${K#* }\"}" | node -pe 'JSON.parse(require("fs").readFileSync(0,"utf8")).device_token')
#   curl -sS -A "$UA" -H "authorization: Bearer $DEV" "$H/device/v1/announcements?since=0" | ANN_ID="$ID" node -e '
#     const feed=JSON.parse(require("fs").readFileSync(0,"utf8"));
#     const row=feed.announcements.find(a=>a.id===process.env.ANN_ID)||feed.announcements[0];
#     const f=Buffer.from(row.frame_hex,"hex"),n=f.readUInt16BE(36),t=38+8*f[3],p=f.subarray(t,t+n);
#     console.log("device token fetched",row.id,"|",f.length,"B | key_id",p[0],"kind",p[1],"| text:",p.subarray(2).toString("utf8"));'
#
set -euo pipefail

BASE="${1:-}"
MODE="${2:-}"
if [ -z "$BASE" ]; then
  printf 'usage: %s <origin> [--no-publish]\n\n' "$0" >&2
  printf 'The origin is never defaulted: this script publishes an announcement and enrols an install,\n' >&2
  printf 'so a guessed origin would write to a real deployment. Name it, e.g.\n' >&2
  printf '  bash %s https://linkup.zuik.us.to\n' "$0" >&2
  exit 2
fi
BASE="${BASE%/}"

DESK_USER="${DESK_USER:-mara.desk}"
if [ -z "${DESK_PASS:-}" ]; then
  printf 'DESK_PASS is required and is never defaulted: the desk password is a live credential, so it is not\n' >&2
  printf 'in this repo. Read it from the desk owner, then:\n' >&2
  printf '  DESK_PASS=... bash %s <origin>\n' "$0" >&2
  exit 2
fi
UA="${UA:-Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36}"
TEXT="${TEXT:-ANNOUNCE-E2E demo: gate 4 is open, use gate 4}"

say() { printf '%s\n' "$*"; }
json() { node -pe 'JSON.parse(require("fs").readFileSync(0,"utf8"))'"$1"; }

say "== ANNOUNCE-E2E live demo =="
say "origin: $BASE"

# ---- 1. a real desk session (the bearer the desk UI holds; never printed) ------------------------
TOK=$(curl -sS -A "$UA" -X POST "$BASE/org/v1/session" \
  -H 'content-type: application/json' -H 'accept: application/json' \
  -d "{\"user\":\"$DESK_USER\",\"pass\":\"$DESK_PASS\"}" | json '.token' 2>/dev/null) || true
if [ -z "${TOK:-}" ] || [ "${TOK}" = "undefined" ]; then
  say "FAIL: desk sign-in did not return a token (wrong password, or Cloudflare 1010 -> keep the browser UA)" >&2
  exit 1
fi
say "desk session: OK for $DESK_USER (token redacted, ${#TOK} chars)"

# ---- 2. publish from the desk (skipped by --no-publish) ------------------------------------------
ANN_ID=""
if [ "$MODE" = "--no-publish" ]; then
  say "publish: skipped (--no-publish) — the device leg will read the newest published announcement"
else
  MADE=$(curl -sS -A "$UA" -X POST "$BASE/org/v1/announcements" \
    -H "authorization: Bearer $TOK" -H 'content-type: application/json' \
    -d "$(node -pe 'JSON.stringify({kind:"alert",text:process.argv[1]})' "$TEXT")")
  ANN_ID=$(printf '%s' "$MADE" | json '.id' 2>/dev/null) || ANN_ID=""
  if [ -z "$ANN_ID" ] || [ "$ANN_ID" = "undefined" ]; then
    say "FAIL: POST /org/v1/announcements was refused: $MADE" >&2
    exit 1
  fi
  say "desk published: id=$ANN_ID kind=$(printf '%s' "$MADE" | json '.kind') text=$(printf '%s' "$MADE" | json '.text')"
  say "                signed frame: $(printf '%s' "$MADE" | json '.frame_hex.length') hex chars"
fi

# ---- 3. a throwaway install (this IS the device token: the install pubkey, spec v2 §5.0) ---------
K=$(node -e '
const c = require("crypto");
const seed = c.randomBytes(32);
const k = c.createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]), format: "der", type: "pkcs8" });
const pk = c.createPublicKey(k).export({ format: "der", type: "spki" }).subarray(12);
const pre = Buffer.concat([Buffer.from("linkup-device-enroll-v1", "ascii"), pk]);
console.log(pk.toString("hex") + " " + c.sign(null, pre, k).toString("hex"));
')
PK="${K% *}"; SIG="${K#* }"
DEV=$(curl -sS -A "$UA" -X POST "$BASE/device/v1/enroll" -H 'content-type: application/json' \
  -d "{\"install_pubkey\":\"$PK\",\"sig\":\"$SIG\"}" | json '.device_token' 2>/dev/null) || DEV=""
if [ -z "${DEV:-}" ] || [ "${DEV}" = "undefined" ]; then
  say "FAIL: POST /device/v1/enroll did not return a device token" >&2
  exit 1
fi
say "device enrolled: token=install_pubkey ${DEV:0:16}… (a phone's bearer, not a server secret)"

# ---- 4. the device token fetches the feed, and the frame is decoded the way a phone decodes it ----
FEED=$(curl -sS -A "$UA" -H "authorization: Bearer $DEV" "$BASE/device/v1/announcements?since=0")
printf '%s' "$FEED" | ANN_ID="$ANN_ID" TEXT="$TEXT" NEWEST="$([ "$MODE" = "--no-publish" ] && echo 1 || echo 0)" \
node -e '
const read = require("fs").readFileSync(0, "utf8");
const feed = JSON.parse(read);
const list = feed.announcements || [];
const row = process.env.NEWEST === "1" ? list[0] : list.find((a) => a.id === process.env.ANN_ID);
if (!row) {
  console.error(`FAIL: the device feed does not contain ${process.env.ANN_ID || "any announcement"} ` +
    `(feed has ${list.length}: ${list.map((a) => a.id).join(", ") || "none"})`);
  process.exit(1);
}
// SPEC §5.1 header + §5.3 BCAST payload, decoded the way a handset does: hop trace first, then
// key_id | kind | UTF-8 body. No server module is used, so this is not the server checking itself.
const f = Buffer.from(row.frame_hex, "hex");
const payloadLen = f.readUInt16BE(36);
const traceEnd = 38 + 8 * f[3];
const payload = f.subarray(traceEnd, traceEnd + payloadLen);
const text = payload.subarray(2).toString("utf8");
console.log(`device token fetched: id=${row.id} kind=${row.kind} bytes=${f.length} dst=${f.subarray(28, 36).toString("hex")}`);
console.log(`  decoded frame: key_id=${payload[0]} kind=0x${payload[1].toString(16).padStart(2, "0")} created_at=${f.readUInt32BE(14)} ttl_sec=${f.readUInt16BE(18)}`);
console.log(`  decoded text : ${text}`);
console.log(`  server_time  : ${feed.server_time}`);
if (process.env.NEWEST === "1") {
  console.log("  (--no-publish: this is the newest announcement already on the desk, not one this run wrote)");
} else if (text !== process.env.TEXT) {
  console.error(`FAIL: the device decoded different text than the desk published\n  desk:   ${process.env.TEXT}\n  device: ${text}`);
  process.exit(1);
} else {
  console.log("  MATCH: the text a device token reads is the text the desk published, from the same signed frame.");
}
'
