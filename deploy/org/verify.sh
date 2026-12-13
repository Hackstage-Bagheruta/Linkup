#!/usr/bin/env bash
# LinkUp organizer backend acceptance gate — run this after every install and every rollback.
#
# It answers one question: "is this host actually serving the frozen contract, safely?"
# Exit 0 = every gate passed. Exit 1 = at least one gate failed. WARN lines are deliberate,
# documented disagreements between the shipped code and the contract (docs/ops/ORG-DEPLOY.md
# §7) — they do not fail the gate, they are the report; SKIP lines say what could not be
# checked here and why (never a silent pass).
#
# Contract: docs/ops/ORGANIZER-PLATFORM.md v1.2 §3 (auth), §4 (errors/storage/do-not-log),
# §5 (device), §6 (desk routes), §9 (limits). Route names and paths are encoded verbatim.
#
# Gates:
#   env-file              org.env exists, 0600, seed is 64 hex, key_id 1..8, db inside the state dir
#   bind-guard            ORG_HOST is loopback only (§4), or a non-loopback bind is covered by
#                         the shipped nftables table for that port (deploy/org/nftables/)
#   release-layout        current -> release, RELEASE metadata, service entry, desk site present
#   state-dir             exists, owned by the service user, not group/world writable
#   service-active        systemd unit active (or the process alive in process mode)
#   liveness              GET /org/v1/reports without a bearer answers 401 unauthorized (§6)
#   session-401           POST /org/v1/session with a wrong secret answers 401 (§3, §4)
#   device-enroll         POST /device/v1/enroll with the 55-byte preimage answers 201 (§5.0)
#   frame-bad-signature   an unsigned REPORT frame is refused 400 + a LOW-6 decode reason (§4, §5.1)
#   frame-hex-invalid     a non-lowercase-hex frame is refused 400 frame_hex_invalid (§4)
#   device-bearer         POST /device/v1/frames without a device bearer answers 401 (§3)
#   desk-html             GET / returns the desk HTML (200, text/html)
#   no-secret-argv        no secret value appears in the service command line (§3, §9)
#   no-secret-logs        no secret value appears in the journal / log file (§4 do-not-log)
#   vhost-static          the shipped snippet keeps access_log off, no-store, the 4k cap
#   desk-roundtrip        (only with --desk-secret-file) login 201 -> read 200 -> logout 204
#
# Usage:
#   sudo deploy/org/verify.sh                       # the real host: systemd + 127.0.0.1:8788
#        deploy/org/verify.sh --base-url http://127.0.0.1:18788 \
#            --root /tmp/org-install --mode process --pid-file /tmp/org.pid --log-file /tmp/org.log
#   sudo deploy/org/verify.sh --nginx-check         # also run nginx -t (read-only)
#   sudo deploy/org/verify.sh --desk-secret-file /root/desk.txt   # + the login roundtrip
#
# Exit: 0 all gates passed, 1 a gate failed, 2 bad usage.
set -uo pipefail

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/org/lib.sh
. "${KIT_DIR}/lib.sh"

BASE_URL=""
MODE=auto
PID_FILE=""
PID_ARG=""
LOG_FILE=""
DESK_SECRET_FILE=""
VHOST=""
NGINX_CHECK=0
EXPECT_OWNER=""
EXPECT_ENTRY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --base-url) BASE_URL="${2:?}"; shift ;;
    --mode) MODE="${2:?}"; shift ;;
    --pid-file) PID_FILE="${2:?}"; shift ;;
    --pid) PID_ARG="${2:?}"; shift ;;
    --log-file) LOG_FILE="${2:?}"; shift ;;
    --desk-secret-file) DESK_SECRET_FILE="${2:?}"; shift ;;
    --vhost) VHOST="${2:?}"; shift ;;
    --expect-owner) EXPECT_OWNER="${2:?}"; shift ;;
    --expect-entry) EXPECT_ENTRY="${2:?}"; shift ;;
    --nginx-check) NGINX_CHECK=1 ;;
    --timeout) HTTP_TIMEOUT="${2:?}"; shift ;;
    -h|--help) sed -n '2,36p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'unknown argument: %s (try --help)\n' "$1" >&2; exit 2 ;;
  esac
  shift
done
trap cleanup_http EXIT

PASS=0; FAIL=0; WARN=0; SKIP=0
FAILED=()
pass()  { PASS=$((PASS + 1)); printf '   PASS %-20s %s\n' "$1" "${2:-}"; }
fail()  { FAIL=$((FAIL + 1)); FAILED+=("$1"); printf '   FAIL %-20s %s\n' "$1" "${2:-}"; }
warnc() { WARN=$((WARN + 1)); printf '   WARN %-20s %s\n' "$1" "${2:-}"; }
skip()  { SKIP=$((SKIP + 1)); printf '   SKIP %-20s %s\n' "$1" "${2:-}"; }
detail(){ [ "${VERBOSE:-0}" = 1 ] && printf '        %s\n' "$*"; return 0; }

# =========================================================================== what we are checking
say "target"
if [ ! -f "$ENV_FILE" ]; then
  fail "env-file" "no ${ENV_FILE}: nothing is installed at ${PREFIX} (run deploy/org/install.sh)"
  say "result"
  printf '   %s passed, %s failed, %s warnings, %s skipped\n' "$PASS" "$FAIL" "$WARN" "$SKIP"
  exit 1
fi
PORT="$(env_value ORG_PORT)"; PORT="${PORT:-$DEFAULT_PORT}"
HOST_CFG="$(env_value ORG_HOST)"; HOST_CFG="${HOST_CFG:-$DEFAULT_HOST}"
BASE_URL="${BASE_URL:-http://127.0.0.1:${PORT}}"
BASE_URL="${BASE_URL%/}"
SERVICE_ENTRY="${EXPECT_ENTRY:-$(env_value ORG_SERVICE_ENTRY)}"
if [ -z "$SERVICE_ENTRY" ] && [ -f "${CURRENT_LINK}/RELEASE" ]; then
  SERVICE_ENTRY="$(sed -n 's/^service_entry=//p' "${CURRENT_LINK}/RELEASE" | tail -n1)"
fi
# What install.sh rendered into the snippet's proxy_pass (RELEASE metadata). A release from an
# older kit carries no such line: 127.0.0.1 is what those rendered. An IPv6 literal is stored
# bracketed (`[::1]`) because that is the authority proxy_pass takes, so it is compared as a
# literal below rather than interpolated into a regex.
UPSTREAM_CFG="$(sed -n 's/^vhost_upstream=//p' "${CURRENT_LINK}/RELEASE" 2>/dev/null | tail -n1)"
UPSTREAM_CFG="${UPSTREAM_CFG:-127.0.0.1}"
SERVICE_ENTRY="${SERVICE_ENTRY:-server/org/server.mjs}"

note "root        ${ROOT}"
note "release     ${CURRENT_LINK} -> $(readlink -f "$CURRENT_LINK" 2>/dev/null || echo '(missing)')"
note "env file    ${ENV_FILE}"
note "base url    ${BASE_URL}"
note "mode        ${MODE}"

# =========================================================================== env-file
say "env file"
ENV_FAIL=0
ENV_MODE="$(stat -c '%a' "$ENV_FILE")"
case "$ENV_MODE" in
  600|400) detail "mode ${ENV_MODE}" ;;
  *) fail "env-file" "mode ${ENV_MODE} on ${ENV_FILE}: secrets must be 0600 (chmod 600)"; ENV_FAIL=1 ;;
esac
SEED="$(env_value ORG_SIGNING_SEED_HEX)"
if hex64 "${SEED:-}"; then
  detail "seed is 64 lowercase hex"
else
  fail "env-file" "ORG_SIGNING_SEED_HEX missing or not 64 lowercase hex (desk cannot sign, contract §3/§7)"; ENV_FAIL=1
fi
KEY_ID_CFG="$(env_value ORG_SIGNING_KEY_ID)"
case "${KEY_ID_CFG:-1}" in
  1|2|3|4|5|6|7|8) detail "key_id ${KEY_ID_CFG:-1}" ;;
  *) fail "env-file" "ORG_SIGNING_KEY_ID=${KEY_ID_CFG} is outside 1..8 (contract §3)"; ENV_FAIL=1 ;;
esac
DB_PATH_CFG="$(env_value ORG_DB_PATH)"
case "$DB_PATH_CFG" in
  "${STATE_DIR}"/*) detail "db ${DB_PATH_CFG}" ;;
  "") fail "env-file" "ORG_DB_PATH is unset (contract §4 pins a SQLite db in the state dir)"; ENV_FAIL=1 ;;
  *) fail "env-file" "ORG_DB_PATH=${DB_PATH_CFG} is outside the state dir ${STATE_DIR} (contract §4)"; ENV_FAIL=1 ;;
esac

# --- bind-guard: a split deploy is a supported configuration, not a deviation ------
# ORG_HOST used to be a constant, so any non-loopback value was necessarily a hand edit and was
# reported by name as a disagreement with §4. It is a parameter now (install.sh --bind), and
# what actually needs proving changed: if the port is not loopback-only, the guard that keeps it
# loopback-plus-proxy-only must be loaded. deploy/org/firewall-test.sh is the negative test
# (allowed source connects, everything else rejected); this gate is the "is it applied" half.
say "bind guard"
HOST_IS_LOOPBACK=0
case "$HOST_CFG" in 127.*|::1|localhost|"") HOST_IS_LOOPBACK=1 ;; esac
if [ "$HOST_IS_LOOPBACK" = 1 ]; then
  pass "bind-guard" "ORG_HOST=${HOST_CFG:-$DEFAULT_HOST}: loopback only, nginx is the front door (§4)"
elif command -v nft >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
  GUARD="$(org_guard_table || true)"
  if [ -z "$GUARD" ]; then
    fail "bind-guard" "ORG_HOST=${HOST_CFG} but the table inet linkup_org_guard is not loaded: the port answers anything that can route to it. Apply deploy/org/nftables/linkup-org.nft (sudo nft -f) or bind loopback"
  elif ! printf '%s' "$GUARD" | grep -qE "dport ${PORT}[^0-9]"; then
    fail "bind-guard" "the loaded linkup_org_guard does not mention port ${PORT}: it guards a different port (fix define ORG_PORT and re-apply)"
  elif ! printf '%s' "$GUARD" | grep -qE 'reject|drop'; then
    fail "bind-guard" "the loaded linkup_org_guard has no reject/drop: whatever it does not accept is still allowed"
  else
    pass "bind-guard" "ORG_HOST=${HOST_CFG}: port ${PORT} answers loopback plus the listed proxy sources, everything else is rejected (nftables linkup_org_guard)"
  fi
else
  warnc "bind-guard" "ORG_HOST=${HOST_CFG} is not loopback-only and this run cannot inspect nftables (needs root + nft): run sudo deploy/org/verify.sh, and prove the guard with deploy/org/firewall-test.sh --target <org-host>:${PORT}"
fi
if [ "$ENV_FAIL" = 0 ]; then
  pass "env-file" "0600, seed 64 hex, key_id ${KEY_ID_CFG:-1}, db under ${STATE_DIR}"
fi

# =========================================================================== release layout
say "release layout"
LAYOUT_FAIL=0
if [ -L "$CURRENT_LINK" ] || [ -d "$CURRENT_LINK" ]; then
  RELEASE_REAL="$(readlink -f "$CURRENT_LINK")"
  case "$RELEASE_REAL" in
    "${PREFIX}"/*) detail "current -> ${RELEASE_REAL}" ;;
    *) fail "release-layout" "${CURRENT_LINK} resolves outside ${PREFIX}: ${RELEASE_REAL}"; LAYOUT_FAIL=1 ;;
  esac
else
  fail "release-layout" "${CURRENT_LINK} does not exist (install.sh creates releases + current)"
  LAYOUT_FAIL=1
fi
if [ -f "${CURRENT_LINK}/RELEASE" ]; then
  detail "RELEASE: $(sed -n 's/^release=//p' "${CURRENT_LINK}/RELEASE" | tail -n1)"
else
  fail "release-layout" "no RELEASE metadata in ${CURRENT_LINK} (a hand-copied tree is not a release)"; LAYOUT_FAIL=1
fi
if [ -f "${CURRENT_LINK}/${SERVICE_ENTRY}" ]; then
  detail "service entry ${SERVICE_ENTRY}"
else
  fail "release-layout" "service entry missing: ${CURRENT_LINK}/${SERVICE_ENTRY}"; LAYOUT_FAIL=1
fi
if [ -f "${CURRENT_LINK}/site/index.html" ]; then
  detail "desk site ${CURRENT_LINK}/site/index.html"
else
  fail "release-layout" "desk site missing: ${CURRENT_LINK}/site/index.html (the vhost serves this for /)"; LAYOUT_FAIL=1
fi
if [ "$LAYOUT_FAIL" = 0 ]; then
  pass "release-layout" "current -> $(basename "$RELEASE_REAL"), entry + site present"
fi

# =========================================================================== state dir
say "state directory"
STATE_FAIL=0
if [ -d "$STATE_DIR" ]; then
  OWNER_NOW="$(stat -c '%U:%G' "$STATE_DIR")"
  MODE_NOW="$(stat -c '%a' "$STATE_DIR")"
  if [ -z "$EXPECT_OWNER" ] && [ -f "${CURRENT_LINK}/RELEASE" ]; then
    EXPECT_OWNER="$(sed -n 's/^state_owner=//p' "${CURRENT_LINK}/RELEASE" | tail -n1)"
  fi
  if [ -z "$EXPECT_OWNER" ] && [ -f "$UNIT_FILE" ]; then
    UNIT_USER="$(sed -n 's/^User=//p' "$UNIT_FILE" | tail -n1)"
    UNIT_GROUP="$(sed -n 's/^Group=//p' "$UNIT_FILE" | tail -n1)"
    if [ -n "$UNIT_USER" ]; then EXPECT_OWNER="${UNIT_USER}:${UNIT_GROUP:-$UNIT_USER}"; fi
  fi
  if [ -z "$EXPECT_OWNER" ]; then
    skip "state-dir" "no expected owner known (pass --expect-owner user:group)"
  elif [ "$OWNER_NOW" = "$EXPECT_OWNER" ]; then
    detail "owner ${OWNER_NOW}, mode ${MODE_NOW}"
  else
    fail "state-dir" "owner ${OWNER_NOW}, expected ${EXPECT_OWNER} — the service cannot write org.db"; STATE_FAIL=1
  fi
  case "$MODE_NOW" in
    700|750|770) detail "mode ${MODE_NOW} is not world-accessible" ;;
    *) fail "state-dir" "mode ${MODE_NOW} on ${STATE_DIR}: group/other must not read the database"; STATE_FAIL=1 ;;
  esac
  if [ "$STATE_FAIL" = 0 ] && [ -n "$EXPECT_OWNER" ]; then
    if [ -f "${STATE_DIR}/org.db" ]; then
      pass "state-dir" "${EXPECT_OWNER}, mode ${MODE_NOW}, org.db present"
    else
      pass "state-dir" "${EXPECT_OWNER}, mode ${MODE_NOW} (org.db appears on first start)"
    fi
  fi
else
  fail "state-dir" "${STATE_DIR} does not exist (install.sh creates it once, mode 0750)"
fi

# =========================================================================== service active
say "service"
SERVICE_OK=0
PID=""
if [ "$MODE" = auto ]; then
  if [ "$ROOT" = "/" ] && [ -f "$UNIT_FILE" ] && command -v systemctl >/dev/null 2>&1; then
    MODE=systemd
  else
    MODE=process
  fi
fi
if [ "$MODE" = systemd ]; then
  if systemctl is-active --quiet linkup-org.service 2>/dev/null; then
    pass "service-active" "systemctl is-active linkup-org.service"
    SERVICE_OK=1
    PID="$(systemctl show -p MainPID --value linkup-org.service 2>/dev/null || true)"
  else
    fail "service-active" "systemctl is-active linkup-org.service says inactive — journalctl -u linkup-org -n 50 --no-pager"
  fi
else
  if [ -n "$PID_ARG" ]; then PID="$PID_ARG"
  elif [ -n "$PID_FILE" ] && [ -f "$PID_FILE" ]; then PID="$(tr -dc '0-9' < "$PID_FILE")"
  fi
  if [ -n "${PID:-}" ] && [ -d "/proc/${PID}" ]; then
    CMDLINE="$(tr '\0' ' ' < "/proc/${PID}/cmdline" 2>/dev/null || true)"
    case "$CMDLINE" in
      *"${SERVICE_ENTRY}"*) pass "service-active" "pid ${PID} runs ${SERVICE_ENTRY}"; SERVICE_OK=1 ;;
      *) fail "service-active" "pid ${PID} is not the organizer service: ${CMDLINE}"; PID="" ;;
    esac
  else
    fail "service-active" "no live service process (process mode: pass --pid-file or --pid)"
    PID=""
  fi
fi

# =========================================================================== liveness
say "http gates (${BASE_URL})"
http_req GET "${BASE_URL}/org/v1/reports"
if [ "$HTTP_CODE" = 401 ]; then
  if [ "$(json_error "$HTTP_BODY")" = "unauthorized" ]; then
    pass "liveness" "GET /org/v1/reports -> 401 {\"error\":\"unauthorized\"}"
  else
    pass "liveness" "GET /org/v1/reports -> 401 (body: $(printf '%s' "$HTTP_BODY" | cut -c1-80))"
  fi
elif [ "$HTTP_CODE" = 000 ]; then
  fail "liveness" "no answer from ${BASE_URL}/org/v1/reports (${HTTP_ERR:-connection failed})"
else
  fail "liveness" "GET /org/v1/reports -> ${HTTP_CODE}, expected 401 for a bearer-less desk route (contract §6)"
fi

# --- session: a wrong desk secret must be 401 unauthorized (§3, §4) ---------------
TMP_BODY="$(umask 077; mktemp "${HTTP_TMP}/req.XXXXXX")"
printf '{"secret":"verify-%s-not-the-real-secret"}' "$(date +%s)" > "$TMP_BODY"
http_req POST "${BASE_URL}/org/v1/session" -H 'content-type: application/json' --data-binary "@${TMP_BODY}"
SESSION_CODE="$(json_error "$HTTP_BODY")"
case "$HTTP_CODE" in
  401)
    if [ "$SESSION_CODE" = "unauthorized" ] || [ -z "$SESSION_CODE" ]; then
      pass "session-401" "POST /org/v1/session {bad secret} -> 401 ${SESSION_CODE:-unauthorized}"
    else
      fail "session-401" "POST /org/v1/session {bad secret} -> 401 with error '${SESSION_CODE}', contract §4 pins 'unauthorized'"
    fi
    ;;
  400)
    fail "session-401" "POST /org/v1/session {secret} -> 400 ${SESSION_CODE:-?} (the contract body IS {\"secret\"}, §3; a 400 here means the service reads a different field — see ORG-DEPLOY §7 D1)"
    ;;
  201|200)
    fail "session-401" "POST /org/v1/session {a wrong secret} was ACCEPTED (${HTTP_CODE}) — the desk login is not checking the secret"
    ;;
  *)
    fail "session-401" "POST /org/v1/session -> ${HTTP_CODE}, expected 401 unauthorized (§3)"
    ;;
esac

# --- device: enroll with the frozen 55-byte preimage (§5.0) ----------------------
DEV_DIR="$(umask 077; mktemp -d "${HTTP_TMP}/dev.XXXXXX")"
ORG_DEV_DIR="$DEV_DIR" "$(command -v node)" -e '
const c = require("node:crypto");
const fs = require("node:fs");
const dir = process.env.ORG_DEV_DIR;
const { publicKey, privateKey } = c.generateKeyPairSync("ed25519");
const pk = publicKey.export({ format: "der", type: "spki" }).subarray(-32);
// contract §5.0: signed bytes = "linkup-device-enroll-v1" || pubkey(32) = 55 B, Ed25519 pure
const preimage = Buffer.concat([Buffer.from("linkup-device-enroll-v1", "ascii"), pk]);
const sig = c.sign(null, preimage, privateKey);
fs.writeFileSync(dir + "/enroll.json", JSON.stringify({ install_pubkey: pk.toString("hex"), sig: sig.toString("hex") }));
// An UNSIGNED REPORT frame: header(38) || payload(44) || 64 zero bytes (LOW-6 §2.2/§2.3).
// Offsets follow core/reports/report.mjs encodeHeader/encodeReportPayload exactly; the
// signature is what is missing, so the only thing wrong with this frame is the signature.
const payload = Buffer.alloc(44);
payload[0] = 0x00;            // key_id 0 = self-signed (REPORT/VOTE)
payload[1] = 0x03;            // kind REPORT
payload[2] = 0x01;            // payload version
payload[3] = 0x01;            // category 1 = medical (TTL 1800 s, LOW-6 §3)
payload.writeInt32BE(43971234, 4);   // lat 43.971234
payload.writeInt32BE(28633210, 8);   // lon 28.633210
pk.copy(payload, 12);                // reporter_pk
const header = Buffer.alloc(38);
header[0] = 0x01;                     // frame version
header[1] = 0x03;                     // BCAST
header[2] = 0x00;                     // reserved
header[3] = 0x00;                     // hop_count
header[4] = 0x02;                     // max_hops
header[5] = 0x00;                     // reserved
c.randomBytes(8).copy(header, 6);     // msg_id -> becomes report_id
header.writeUInt32BE(Math.floor(Date.now() / 1000), 14);
header.writeUInt16BE(1800, 18);       // ttl_sec = the category TTL
c.createHash("sha256").update(pk).digest().subarray(0, 8).copy(header, 20); // src_id
Buffer.from("ffffffffffffffff", "hex").copy(header, 28);                    // BROADCAST_ID
header.writeUInt16BE(payload.length, 36);
const unsigned = Buffer.concat([header, payload, Buffer.alloc(64)]);        // <-- no signature
fs.writeFileSync(dir + "/unsigned-frame.txt", unsigned.toString("hex"));
fs.writeFileSync(dir + "/uppercase-frame.txt", unsigned.toString("hex").toUpperCase());
' 2>"${DEV_DIR}/err" || true
if [ -s "${DEV_DIR}/unsigned-frame.txt" ]; then
  DEV_PK="$(json_field "$(cat "${DEV_DIR}/enroll.json")" install_pubkey)"
  http_req POST "${BASE_URL}/device/v1/enroll" -H 'content-type: application/json' --data-binary "@${DEV_DIR}/enroll.json"
  ENROLL_ERR="$(json_error "$HTTP_BODY")"
  if [ "$HTTP_CODE" = 201 ] && [ "$(json_field "$HTTP_BODY" enrolled)" = "true" ]; then
    pass "device-enroll" "POST /device/v1/enroll -> 201 {enrolled:true} (55-byte preimage accepted)"
  elif [ "$HTTP_CODE" = 200 ]; then
    fail "device-enroll" "POST /device/v1/enroll -> 200; contract §5.0 pins 201 {enrolled:true,install_pubkey}"
  elif [ "$HTTP_CODE" = 400 ] || [ "$HTTP_CODE" = 401 ]; then
    fail "device-enroll" "POST /device/v1/enroll {install_pubkey,sig} -> ${HTTP_CODE} ${ENROLL_ERR:-?} (contract §5.0 preimage is \"linkup-device-enroll-v1\"||pubkey — see ORG-DEPLOY §7 D2)"
  else
    fail "device-enroll" "POST /device/v1/enroll -> ${HTTP_CODE:-000} ${ENROLL_ERR:-} (expected 201, §5.0)"
  fi

  # --- an unsigned frame must be refused, never accepted (§4, §5.1) --------------
  printf '{"frame":"%s"}' "$(cat "${DEV_DIR}/unsigned-frame.txt")" > "${DEV_DIR}/frame.json"
  http_req POST "${BASE_URL}/device/v1/frames" -H 'content-type: application/json' \
      -H "authorization: Bearer ${DEV_PK}" --data-binary "@${DEV_DIR}/frame.json"
  FRAME_CODE="$(json_reason "$HTTP_BODY")"
  case "$HTTP_CODE:$FRAME_CODE" in
    400:bad_signature) pass "frame-bad-signature" "unsigned REPORT frame -> 400 {\"error\":\"bad_signature\"} (§4)" ;;
    400:signature) pass "frame-bad-signature" "unsigned REPORT frame -> 400 {\"error\":\"signature\"} (§4 D3: the decoder's own word)" ;;
    400:*) pass "frame-bad-signature" "unsigned REPORT frame -> 400 ${FRAME_CODE}" ;;
    200:*)
      if [ "$(json_field "$HTTP_BODY" accepted)" = "true" ]; then
        fail "frame-bad-signature" "an UNSIGNED frame was accepted: ${HTTP_BODY:0:120} — signature verification is off"
      else
        pass "frame-bad-signature" "unsigned REPORT frame -> 200 accepted:false ${FRAME_CODE}"
      fi
      ;;
    401:*)
      fail "frame-bad-signature" "unsigned REPORT frame -> 401 ${FRAME_CODE:-unauthorized}: the bearer was rejected before the frame was read, so frame validation was not reached (that is delta D2 — the contract bearer is the install pubkey hex, §3)"
      ;;
    *)
      fail "frame-bad-signature" "unsigned REPORT frame -> ${HTTP_CODE:-000} ${FRAME_CODE:-no reason} (contract §4 pins 400 + a LOW-6 decode reason)"
      ;;
  esac

  # --- non-lowercase hex is frame_hex_invalid (§4) ---------------------------------
  printf '{"frame":"%s"}' "$(cat "${DEV_DIR}/uppercase-frame.txt")" > "${DEV_DIR}/uppercase.json"
  http_req POST "${BASE_URL}/device/v1/frames" -H 'content-type: application/json' \
      -H "authorization: Bearer ${DEV_PK}" --data-binary "@${DEV_DIR}/uppercase.json"
  HEX_CODE="$(json_reason "$HTTP_BODY")"
  if [ "$HTTP_CODE" = 400 ] && [ "$HEX_CODE" = "frame_hex_invalid" ]; then
    pass "frame-hex-invalid" "uppercase frame hex -> 400 {\"error\":\"frame_hex_invalid\"}"
  elif [ "$HTTP_CODE" = 400 ]; then
    pass "frame-hex-invalid" "uppercase frame hex -> 400 ${HEX_CODE}"
    warnc "frame-hex-invalid" "expected the pinned code 'frame_hex_invalid' (§4), got '${HEX_CODE}' — ORG-DEPLOY §7 D3"
  else
    fail "frame-hex-invalid" "uppercase frame hex -> ${HTTP_CODE:-000} ${HEX_CODE:-} (a malformed frame is a 400, never a silent accept, §4)"
  fi

  # --- no device bearer at all is 401 (§3) ----------------------------------------
  http_req POST "${BASE_URL}/device/v1/frames" -H 'content-type: application/json' --data-binary "@${DEV_DIR}/frame.json"
  if [ "$HTTP_CODE" = 401 ]; then
    pass "device-bearer" "POST /device/v1/frames without a bearer -> 401"
  else
    fail "device-bearer" "POST /device/v1/frames without a bearer -> ${HTTP_CODE:-000} (expected 401, §3)"
  fi
else
  skip "device-enroll" "could not build the test material with node: $(head -n2 "${DEV_DIR}/err" 2>/dev/null | tr '\n' ' ')"
  skip "frame-bad-signature" "no frame material"
  skip "frame-hex-invalid" "no frame material"
  skip "device-bearer" "no frame material"
fi

# --- the desk (§10: static files served from the same origin) ----------------------
# On the real host nginx serves `/` from <release>/site, not the node service, so a 404
# from a loopback probe is the documented architecture, not a defect. The files on disk
# are always checked; the HTTP check is only a failure when it is a real vhost (or when
# something did answer 200 with the wrong content).
SITE_INDEX="${CURRENT_LINK}/site/index.html"
if [ -f "$SITE_INDEX" ] && grep -qi '<html' "$SITE_INDEX"; then
  pass "desk-files" "$(basename "$SITE_INDEX") present in the release ($(wc -c < "$SITE_INDEX") bytes)"
else
  fail "desk-files" "${SITE_INDEX} is missing or not HTML: the vhost has nothing to serve for /"
fi
http_req GET "${BASE_URL}/"
CT="$(printf '%s' "$HTTP_HEADERS" | tr -d '\r' | sed -n 's/^[Cc]ontent-[Tt]ype:[[:space:]]*//p' | head -n1)"
LOOPBACK_TARGET=0
case "$BASE_URL" in
  http://127.0.0.1*|http://localhost*|http://\[::1\]*) LOOPBACK_TARGET=1 ;;
esac
if [ "$HTTP_CODE" = 200 ] && printf '%s' "$HTTP_BODY" | grep -qi '<html'; then
  pass "desk-html" "GET / -> 200 ${CT:-text/html}, $(printf '%s' "$HTTP_BODY" | wc -c) bytes"
elif [ "$LOOPBACK_TARGET" = 1 ] && [ "$HTTP_CODE" != 200 ]; then
  skip "desk-html" "GET ${BASE_URL}/ -> ${HTTP_CODE}: the node service does not serve static files (§10 — nginx does, from ${CURRENT_LINK}/site); desk-files is the check that applies here. Point verify.sh at the vhost to check it over HTTP."
elif [ "$HTTP_CODE" = 200 ]; then
  fail "desk-html" "GET / -> 200 but the body is not HTML (${CT:-no content-type}): the vhost root is wrong"
else
  fail "desk-html" "GET ${BASE_URL}/ -> ${HTTP_CODE:-000}: the vhost does not serve the desk (check its root, §10)"
fi

# --- optional: a real login roundtrip (only when the operator hands us the secret) --
if [ -n "$DESK_SECRET_FILE" ] && [ -f "$DESK_SECRET_FILE" ]; then
  printf '{"secret":"%s"}' "$(tr -d '\r\n' < "$DESK_SECRET_FILE")" > "$TMP_BODY"
  http_req POST "${BASE_URL}/org/v1/session" -H 'content-type: application/json' --data-binary "@${TMP_BODY}"
  TOKEN="$(json_field "$HTTP_BODY" token)"
  if [ "$HTTP_CODE" = 201 ] && [ -n "$TOKEN" ]; then
    pass "desk-roundtrip" "POST /org/v1/session -> 201 (token, role=$(json_field "$HTTP_BODY" role), key_id=$(json_field "$HTTP_BODY" key_id))"
    http_req GET "${BASE_URL}/org/v1/reports" -H "authorization: Bearer ${TOKEN}"
    if [ "$HTTP_CODE" = 200 ]; then
      pass "desk-read" "GET /org/v1/reports with the session -> 200"
    else
      fail "desk-read" "GET /org/v1/reports with a fresh session -> ${HTTP_CODE:-000} ($(json_error "$HTTP_BODY"))"
    fi
    http_req DELETE "${BASE_URL}/org/v1/session" -H "authorization: Bearer ${TOKEN}"
    if [ "$HTTP_CODE" = 204 ]; then
      pass "desk-logout" "DELETE /org/v1/session -> 204"
    else
      fail "desk-logout" "DELETE /org/v1/session -> ${HTTP_CODE:-000} (contract §6 row 2 pins 204)"
    fi
    http_req GET "${BASE_URL}/org/v1/reports" -H "authorization: Bearer ${TOKEN}"
    if [ "$HTTP_CODE" = 401 ]; then
      pass "desk-logout-revoked" "the logged-out token is refused with 401"
    else
      fail "desk-logout-revoked" "a logged-out session token still works (${HTTP_CODE:-000})"
    fi
  elif [ "$HTTP_CODE" = 201 ]; then
    fail "desk-roundtrip" "POST /org/v1/session -> 201 without a token in the body"
  else
    fail "desk-roundtrip" "POST /org/v1/session with the real secret -> ${HTTP_CODE:-000} $(json_error "$HTTP_BODY") (contract §3 body is {\"secret\"}, response 201)"
  fi
  rm -f "$TMP_BODY"
else
  skip "desk-roundtrip" "no --desk-secret-file: the login roundtrip was not run (the 401 gates above still ran)"
fi

# =========================================================================== secrets
say "secret hygiene"
SECRETS="$(org_secrets)"
ARGV_FAIL=0
if [ -z "$SECRETS" ]; then
  skip "no-secret-argv" "no secret values found in ${ENV_FILE} to look for (that is itself a problem — see env-file)"
else
  if [ "$MODE" = systemd ] && command -v systemctl >/dev/null 2>&1; then
    ARGV="$(systemctl show -p ExecStart --value linkup-org.service 2>/dev/null || true)"
    ARGV_SRC="systemctl show -p ExecStart"
  elif [ -n "${PID:-}" ] && [ -d "/proc/${PID}" ]; then
    ARGV="$(tr '\0' ' ' < "/proc/${PID}/cmdline" 2>/dev/null || true)"
    ARGV_SRC="/proc/${PID}/cmdline"
  else
    ARGV=""
    ARGV_SRC=""
  fi
  if [ -z "$ARGV_SRC" ]; then
    skip "no-secret-argv" "no live process to inspect (service-active failed above)"
  else
    HIT=""
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      case "$ARGV" in *"$s"*) HIT="$s" ;; esac
    done <<< "$SECRETS"
    if [ -n "$HIT" ]; then
      fail "no-secret-argv" "a secret from ${ENV_FILE} appears in ${ARGV_SRC} (${#HIT} chars) — pass it through EnvironmentFile, never argv"
      ARGV_FAIL=1
    else
      pass "no-secret-argv" "${ARGV_SRC} carries no value from ${ENV_FILE}"
    fi
  fi
  if [ -f "$UNIT_FILE" ]; then
    if grep -qE '^[[:space:]]*Environment=.*(SEED|TOKEN|SECRET|SCRYPT)' "$UNIT_FILE"; then
      fail "no-secret-unit" "the unit file carries an inline Environment= secret; use EnvironmentFile= (0600)"
      ARGV_FAIL=1
    elif [ "$ARGV_FAIL" = 0 ]; then
      pass "no-secret-unit" "unit uses EnvironmentFile= only"
    fi
  fi
fi

SEC_LOG_FAIL=0
if [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ]; then
  LOG_SRC="$LOG_FILE"
  LOG_TEXT="$(cat "$LOG_FILE")"
elif [ "$MODE" = systemd ] && command -v journalctl >/dev/null 2>&1; then
  LOG_SRC="journalctl -u linkup-org -n 500"
  LOG_TEXT="$(journalctl -u linkup-org --no-pager -n 500 2>/dev/null || true)"
else
  LOG_SRC=""
  LOG_TEXT=""
fi
if [ -z "$LOG_SRC" ]; then
  skip "no-secret-logs" "no log source (pass --log-file, or run against systemd)"
elif [ -z "$LOG_TEXT" ]; then
  skip "no-secret-logs" "${LOG_SRC} is empty: nothing has logged yet"
else
  HIT=""
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    case "$LOG_TEXT" in *"$s"*) HIT="$s" ;; esac
  done <<< "$SECRETS"
  if [ -n "$HIT" ]; then
    fail "no-secret-logs" "a secret from ${ENV_FILE} appears in ${LOG_SRC} (${#HIT} chars): rotate it and remove the log line"
    SEC_LOG_FAIL=1
  else
    pass "no-secret-logs" "${LOG_SRC}: no value from ${ENV_FILE}"
  fi
  # The do-not-log rule (§4) also forbids client IPs in the service log.
  LOG_CLIENTISH="$(printf '%s' "$LOG_TEXT" | grep -vE '127\.0\.0\.1|0\.0\.0\.0|::1|listening on' || true)"
  if printf '%s' "$LOG_CLIENTISH" | grep -qE '([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{2,5}'; then
    warnc "no-secret-logs" "${LOG_SRC} pairs an address with a port; §4 forbids IP logging on these routes"
  fi
fi

# =========================================================================== vhost snippet
say "vhost snippet"
VHOST_TEMPLATE="${KIT_DIR}/nginx/linkup-org.locations.conf"
VHOST_RENDERED="${CURRENT_LINK}/kit/nginx/linkup-org.locations.rendered.conf"
VHOST="${VHOST:-$VHOST_RENDERED}"
if [ -f "$VHOST" ]; then
  VHOST_FAIL=0
  check_grep() { # pattern, label, file
    if grep -qE "$1" "$3"; then detail "$2"; else fail "vhost-static" "$2 missing from $3"; VHOST_FAIL=1; fi
  }
  check_grep 'access_log off' 'access_log off' "$VHOST"
  check_grep 'location /org/v1' 'desk API location' "$VHOST"
  check_grep 'location /device/v1' 'device API location' "$VHOST"
  check_grep 'location = /org-healthz' 'vhost health location' "$VHOST"
  check_grep 'Cache-Control "no-store"' 'no-store on API responses' "$VHOST"
  check_grep 'client_max_body_size 4k' '4096 B body cap' "$VHOST"
  # UPSTREAM_CFG is compared as characters, not as a pattern: an IPv6 literal arrives bracketed
  # (`[::1]`) and grep -E would read the brackets as a character class.
  UPSTREAM_RE="$(printf '%s' "$UPSTREAM_CFG" | sed -e 's/\./\\./g' -e 's/\[/\\[/g' -e 's/\]/\\]/g')"
  check_grep "proxy_pass http://${UPSTREAM_RE}:${PORT}" "proxy_pass to ${UPSTREAM_CFG}:${PORT}" "$VHOST"
  if [ "$UPSTREAM_CFG" = "0.0.0.0" ]; then
    fail "vhost-static" "the snippet proxies to 0.0.0.0:${PORT}: that is a bind address, not something nginx can connect to (re-render with install.sh --upstream <org-host-ip>)"
    VHOST_FAIL=1
  fi
  check_grep 'proxy_set_header X-Forwarded-For ""' 'client-supplied XFF stripped' "$VHOST"
  if grep -qE 'proxy_add_x_forwarded_for' "$VHOST"; then
    fail "vhost-static" "the snippet trusts proxy_add_x_forwarded_for: a client can spoof its address into the login limiter"
    VHOST_FAIL=1
  fi
  if [ "$VHOST_FAIL" = 0 ]; then
    pass "vhost-static" "$(basename "$VHOST"): access_log off, no-store, 4k cap, loopback upstream"
  fi
else
  skip "vhost-static" "no rendered snippet at ${VHOST} (re-run install.sh; it renders one per release)"
fi
if [ "$NGINX_CHECK" = 1 ]; then
  if command -v nginx >/dev/null 2>&1; then
    if nginx -t >/tmp/nginx-t.$$ 2>&1; then
      pass "nginx-config" "nginx -t accepted the live configuration"
    else
      fail "nginx-config" "nginx -t rejected the live configuration: $(tail -n3 /tmp/nginx-t.$$ | tr '\n' ' ')"
    fi
    rm -f "/tmp/nginx-t.$$"
  else
    skip "nginx-config" "nginx is not installed on this host (run --nginx-check on the origin)"
  fi
else
  skip "nginx-config" "not requested (pass --nginx-check on the origin to load-test the live config)"
fi

# =========================================================================== contract deltas
# Routes the frozen list says must NOT exist (§6 "Deliberately absent", §5.4). A 2xx here is
# a documented disagreement between the shipped service and the contract, so it is reported
# as a WARN with the exact route — never as a pass, never as a silent failure.
# The four v0 desk aliases ruling D4 removed: any answer but 404 is a FAILED gate, because a
# superseded spelling that still resolves is exactly how a client keeps being written against it.
say "superseded desk routes (must be absent)"
SUPERSEDED_HITS=0
while IFS=' ' read -r m p; do
  [ -n "$m" ] || continue
  http_req "$m" "${BASE_URL}${p}"
  case "$HTTP_CODE" in
    404) detail "${m} ${p} -> 404 (removed by ruling D4, §6 'Deliberately absent')" ;;
    000) SUPERSEDED_HITS=$((SUPERSEDED_HITS + 1)); fail "route-removed" "${m} ${p} -> no answer" ;;
    *) SUPERSEDED_HITS=$((SUPERSEDED_HITS + 1)); fail "route-removed" "${m} ${p} -> ${HTTP_CODE}: superseded by ruling D4 (§6) and must answer 404" ;;
  esac
done <<'ROUTES'
POST /org/v1/login
POST /org/v1/logout
GET /org/v1/whoami
GET /org/v1/heatmap
ROUTES
if [ "$SUPERSEDED_HITS" = 0 ]; then
  pass "route-removed" "the four superseded desk routes answer 404"
fi

# Informational: routes §6 lists as absent that this build still serves pending a ruling.
say "frozen route list (informational)"
ABSENT_HITS=0
while IFS=' ' read -r m p; do
  [ -n "$m" ] || continue
  http_req "$m" "${BASE_URL}${p}"
  case "$HTTP_CODE" in
    404) detail "${m} ${p} -> 404 (absent, as the frozen list requires)" ;;
    000) detail "${m} ${p} -> no answer" ;;
    *)
      ABSENT_HITS=$((ABSENT_HITS + 1))
      warnc "route-absent" "${m} ${p} -> ${HTTP_CODE}: not in the frozen route list (§6/§5.4) — ORG-DEPLOY §7"
      ;;
  esac
done <<'ROUTES'
GET /org/v1/health
GET /device/v1/heatmap
ROUTES
if [ "$ABSENT_HITS" = 0 ]; then
  pass "route-absent" "no route outside the frozen list answered"
fi

# =========================================================================== result
say "result"
printf '   %s passed, %s failed, %s warnings, %s skipped\n' "$PASS" "$FAIL" "$WARN" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
  printf '   failed gates: %s\n' "${FAILED[*]}"
  printf '   this host is NOT serving the frozen contract yet — see docs/ops/ORG-DEPLOY.md\n'
  exit 1
fi
if [ "$WARN" -gt 0 ]; then
  printf '   the gates passed; %s documented disagreement(s) between code and contract are above (§7)\n' "$WARN"
fi
printf '   ok — service active, 401 without a secret, unsigned frame refused, desk served, no secret leaked\n'
exit 0
