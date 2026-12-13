#!/usr/bin/env bash
# deploy/org/selftest.sh — prove the deploy kit before anyone points it at a host.
#
# It runs install.sh, verify.sh and rollback.sh against a THROWAWAY install root, on a high
# port, as the current user: no root, no systemd, no nginx, no live host, nothing outside
# $TMPDIR. It then proves both the happy path and three deliberate failures, so a green run
# means the gate has teeth rather than "verify.sh prints PASS a lot".
#
# What it proves, in order:
#   1  install.sh --dry-run writes nothing and says what it would do
#   2  install.sh creates the release + current symlink, state dir, 0600 env, unit, snippet
#   3  re-running install.sh changes nothing and never touches the state dir
#   4  the service runs (as a plain process) and verify.sh passes every gate
#   5  install.sh provisions the desk user (POST /org/v1/users) and the login roundtrip works;
#      a second provisioning run reports "already signs in" and changes nothing
#   6  DELIBERATE FAILURE: a signing seed removed from org.env   -> verify.sh exits 1
#   7  DELIBERATE FAILURE: org.env readable by others            -> verify.sh exits 1
#   8  DELIBERATE FAILURE: the service stopped                   -> verify.sh exits 1
#   9  a second release + rollback.sh returns to the first, state untouched
#  10  rollback.sh --dry-run changes nothing; --list is honest
#  11  install.sh creates the service user/group on a host that has neither (a user namespace
#      with a clean /etc stands in for a fresh container), and a second run leaves it alone
#  12  the shipped nftables guard is real: firewall-test.sh loads it into a throwaway network
#      namespace, where the proxy source connects and everything else is rejected
#  13  --bind/--upstream are parameters: a 0.0.0.0 install records the bind, renders the vhost
#      for the proxy host, and verify.sh gates the deviation instead of warning about it.
#      A non-loopback bind is REFUSED unless the shipped guard is already loaded (or the run
#      opts in with --allow-unguarded-bind), and an IPv6 --upstream is bracketed in proxy_pass
#
# The service under test is deploy/org/selftest/contract-fixture-server.mjs — a labelled test
# double, not the product backend (server/org lives on branch feat/org-backend). The kit is
# what is being tested here, not the organizer service.
#
# Usage:
#   deploy/org/selftest.sh              # full run, cleans up after itself
#   deploy/org/selftest.sh --keep       # keep the temp root and print its path
#   deploy/org/selftest.sh --source DIR # use another source tree (default: this repo)
#   deploy/org/selftest.sh --port 18790 # pin the port (default: first free in 18788..18848)
#
# Exit: 0 every scenario behaved as documented, 1 at least one did not.
set -uo pipefail

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${KIT_DIR}/../.." && pwd)"

NOTE() { printf '\n\033[1m== %s\033[0m\n' "$*" 2>/dev/null || printf '\n== %s\n' "$*"; }
OK()   { printf '   PASS  %s\n' "$*"; PASSED=$((PASSED + 1)); }
BAD()  { printf '   FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
INFO() { printf '   info  %s\n' "$*"; }
DIE()  { printf '   FAIL  %s\n' "$*"; exit 1; }
PASSED=0; FAILED=0

SOURCE="$REPO_ROOT"
KEEP=0
PORT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=1 ;;
    --source) SOURCE="${2:?}"; shift ;;
    --port) PORT="${2:?}"; shift ;;
    -h|--help) sed -n '2,42p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

# The task rule for this kit: scratch space lives in $HOME/.cache/tmp.
: "${TMPDIR:=${HOME}/.cache/tmp}"
export TMPDIR
mkdir -p "$TMPDIR"

for bin in node curl install mktemp; do
  command -v "$bin" >/dev/null 2>&1 || DIE "missing prerequisite: ${bin}"
done

if [ -z "$PORT" ]; then
  for p in $(seq 18788 18848); do
    if ! (exec 3<>"/dev/tcp/127.0.0.1/${p}") 2>/dev/null; then PORT="$p"; break; fi
  done
fi
[ -n "$PORT" ] || DIE "no free port in 18788..18848"
INFO "port ${PORT} is free (no root, no systemd, no nginx on this run)"

WORK="$(mktemp -d "${TMPDIR}/org-selftest.XXXXXX")"
ROOT_DIR="${WORK}/root"
export LINKUP_ORG_ROOT="$ROOT_DIR"
ENV_FILE="${ROOT_DIR}/etc/linkup-org/org.env"
PREFIX="${ROOT_DIR}/opt/linkup-org"
STATE_DIR="${ROOT_DIR}/var/lib/linkup-org"
UNIT_FILE="${ROOT_DIR}/etc/systemd/system/linkup-org.service"
LOG_FILE="${WORK}/service.log"
PID_FILE="${WORK}/service.pid"
DESK_SECRET_FILE="${WORK}/desk-secret.txt"
BASE_URL="http://127.0.0.1:${PORT}"
INSTALL="${KIT_DIR}/install.sh"
VERIFY="${KIT_DIR}/verify.sh"
ROLLBACK="${KIT_DIR}/rollback.sh"
SVC_PID=""

cleanup() {
  if [ -n "$SVC_PID" ] && kill -0 "$SVC_PID" 2>/dev/null; then
    kill "$SVC_PID" 2>/dev/null || true
    wait "$SVC_PID" 2>/dev/null || true
  fi
  if [ "$KEEP" = 1 ]; then
    printf '\n   kept: %s\n' "$WORK"
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

# One high-entropy desk secret for this run, 0600, outside the install root.
(umask 077; node -e 'process.stdout.write(require("node:crypto").randomBytes(18).toString("hex"))' > "$DESK_SECRET_FILE")
chmod 600 "$DESK_SECRET_FILE"

install_args=(
  --source "$SOURCE"
  --no-systemd
  --port "$PORT"
  --payload "organizer-web"
  --with "deploy/org/selftest"
  --service-entry "deploy/org/selftest/contract-fixture-server.mjs"
  --desk-secret-file "$DESK_SECRET_FILE"
)

start_service() {
  ( set -a; . "$ENV_FILE"; set +a; exec node "${PREFIX}/current/deploy/org/selftest/contract-fixture-server.mjs" ) \
    >"$LOG_FILE" 2>&1 &
  SVC_PID=$!
  printf '%s\n' "$SVC_PID" > "$PID_FILE"
  for _ in $(seq 1 60); do
    code="$(curl -s -o /dev/null -m 1 -w '%{http_code}' "${BASE_URL}/org/v1/reports" 2>/dev/null || true)"
    if [ -n "$code" ] && [ "$code" != "000" ]; then return 0; fi
    sleep 0.2
  done
  return 1
}
stop_service() {
  if [ -n "$SVC_PID" ] && kill -0 "$SVC_PID" 2>/dev/null; then
    kill "$SVC_PID" 2>/dev/null || true
    wait "$SVC_PID" 2>/dev/null || true
  fi
  SVC_PID=""
  : > "$PID_FILE"
}
run_verify() { # extra args... -> writes $WORK/verify.out, returns verify's exit code
  "$VERIFY" --mode process --base-url "$BASE_URL" --pid-file "$PID_FILE" --log-file "$LOG_FILE" "$@" \
    >"$WORK/verify.out" 2>&1
}
expect() { # description, expected-status, actual-status
  if [ "$2" = "$3" ]; then OK "$1 (exit ${3})"; else BAD "$1 (exit ${3}, expected ${2})"; fi
}
grep_out() { grep -qE -e "$1" "$2" 2>/dev/null; }
expect_line() { # description, pattern, file, [absent]
  if [ "${4:-}" = "absent" ]; then
    if grep_out "$2" "$3"; then BAD "$1 — '${2}' must NOT appear"; else OK "$1"; fi
  else
    if grep_out "$2" "$3"; then OK "$1"; else BAD "$1 — '${2}' not found in $(basename "$3")"; fi
  fi
}

# =========================================================================== 1. dry-run
NOTE "1. install.sh --dry-run writes nothing"
[ -e "$ROOT_DIR" ] && DIE "the throwaway root already exists: ${ROOT_DIR}"
"$INSTALL" --dry-run "${install_args[@]}" > "$WORK/dryrun.out" 2>&1
expect "dry-run exits 0" 0 "$?"
if [ -e "$ROOT_DIR" ]; then
  BAD "dry-run created ${ROOT_DIR} — it must change nothing"
else
  OK "dry-run created nothing under ${ROOT_DIR}"
fi
expect_line "dry-run prints the env write" 'would: write .*org\.env' "$WORK/dryrun.out"
expect_line "dry-run prints the symlink switch" "would: point current" "$WORK/dryrun.out"
expect_line "dry-run prints the unit install" 'would: install .*linkup-org\.service' "$WORK/dryrun.out"
expect_line "dry-run says nothing was written" 'nothing was written' "$WORK/dryrun.out"

# The other half of that promise: "--dry-run ... need no root" (install.sh header). The run above
# uses a throwaway root, where require_root() short-circuits, so it could not see the gate. Run
# the same command as the current user against the REAL / — every step must print "would:" and
# touch nothing. The four real paths are compared before and after, which keeps the check honest
# on a host that already carries an install (CT120): it must not gain or lose anything either.
REAL_PATHS="/opt/linkup-org /var/lib/linkup-org /etc/linkup-org /var/log/linkup-org"
real_state() { local p out=""; for p in $REAL_PATHS; do [ -e "$p" ] && out="${out}${p} "; done; printf '%s' "$out"; return 0; }
REAL_BEFORE="$(real_state)"
env -u LINKUP_ORG_ROOT -u LINKUP_ORG_PREFIX -u LINKUP_ORG_STATE_DIR -u LINKUP_ORG_ETC_DIR \
    -u LINKUP_ORG_ENV -u LINKUP_ORG_UNIT_DIR -u LINKUP_ORG_UNIT -u LINKUP_ORG_LOG_DIR \
    "$INSTALL" --dry-run --source "$SOURCE" > "$WORK/dryrun-real-root.out" 2>&1
expect "dry-run against the real / exits 0 as $(id -un) (it needs no root)" 0 "$?"
expect_line "dry-run against the real / plans the account it would create" \
  'would: (groupadd|useradd)|service user .* nothing to create' "$WORK/dryrun-real-root.out"
REAL_AFTER="$(real_state)"
if [ "$REAL_BEFORE" = "$REAL_AFTER" ]; then
  OK "dry-run against the real / created nothing (${REAL_AFTER:-nothing present before or after})"
else
  BAD "dry-run against the real / changed the host: before [${REAL_BEFORE}] after [${REAL_AFTER}]"
fi

# =========================================================================== 2. install
NOTE "2. install.sh against a throwaway root (no root, no systemd)"
"$INSTALL" "${install_args[@]}" --release-id selftest-1 > "$WORK/install1.out" 2>&1
INSTALL1_RC=$?
expect "install exits 0" 0 "$INSTALL1_RC"
if [ "$INSTALL1_RC" -ne 0 ]; then sed -n '1,60p' "$WORK/install1.out"; fi

if [ -L "$PREFIX/current" ] && [ "$(readlink -f "$PREFIX/current")" = "${PREFIX}/selftest-1" ]; then
  OK "current -> selftest-1 (release dir + symlink)"
else
  BAD "current symlink is wrong: $(readlink -f "$PREFIX/current" 2>/dev/null)"
fi
[ -f "${PREFIX}/selftest-1/RELEASE" ] && OK "RELEASE metadata written" || BAD "RELEASE metadata missing"
[ -f "${PREFIX}/current/site/index.html" ] && OK "desk site staged at current/site/index.html" || BAD "desk site missing"
[ -f "${PREFIX}/current/kit/install.sh" ] && OK "the kit is copied into the release (auditable)" || BAD "kit copy missing"
if [ -f "$ENV_FILE" ]; then
  mode="$(stat -c '%a' "$ENV_FILE")"
  if [ "$mode" = "600" ]; then OK "org.env is 0600"; else BAD "org.env mode ${mode}, expected 600"; fi
  if grep -qE "^ORG_SIGNING_SEED_HEX='?[0-9a-f]{64}'?$" "$ENV_FILE"; then OK "org.env carries a 64-hex Ed25519 seed"; else BAD "no usable seed in org.env"; fi
  if grep -qE '^ORG_DESK_SECRET_SCRYPT=' "$ENV_FILE"; then
    BAD "org.env carries ORG_DESK_SECRET_SCRYPT — the service never reads it (RUNBOOK §D5); the desk hash belongs in an org_users row"
  else
    OK "org.env carries no desk password/hash (RUNBOOK §D5: it is an org_users row, not a variable)"
  fi
  if printf '%s' "$(sed -n 's/^ORG_DESK_TOKEN=//p' "$ENV_FILE" | tr -d "'\"")" | grep -qE '^[0-9a-f]{32,}$'; then
    OK "org.env carries the ORG_DESK_TOKEN bootstrap bearer (the provisioning credential)"
  else
    BAD "ORG_DESK_TOKEN is missing or too short: the desk user cannot be provisioned"
  fi
  if grep -qE '^ORG_DB_PATH=.*/var/lib/linkup-org/org\.db$' "$ENV_FILE"; then OK "ORG_DB_PATH points into the state dir"; else BAD "ORG_DB_PATH is not in the state dir"; fi
else
  BAD "org.env was not written"
fi
if [ -d "$STATE_DIR" ]; then
  smode="$(stat -c '%a' "$STATE_DIR")"
  if [ "$smode" = "750" ]; then OK "state dir created once, mode 0750"; else BAD "state dir mode ${smode}, expected 750"; fi
else
  BAD "state dir was not created"
fi
if [ -f "$UNIT_FILE" ]; then
  expect_line "unit uses EnvironmentFile=" '^EnvironmentFile=' "$UNIT_FILE"
  expect_line "unit launches through current with --preserve-symlinks-main" '^ExecStart=.*--preserve-symlinks-main .*/current/' "$UNIT_FILE"
  expect_line "unit carries no inline secret" '^Environment=\*' "$UNIT_FILE" absent
  expect_line "unit does not set MemoryDenyWriteExecute (V8 needs its JIT)" '^MemoryDenyWriteExecute=' "$UNIT_FILE" absent
else
  BAD "the systemd unit was not rendered"
fi
RENDERED_VHOST="${PREFIX}/selftest-1/kit/nginx/linkup-org.locations.rendered.conf"
if [ -f "$RENDERED_VHOST" ]; then
  expect_line "rendered vhost proxies to 127.0.0.1:${PORT}" "proxy_pass http://127.0.0.1:${PORT};" "$RENDERED_VHOST"
  expect_line "rendered vhost serves the release site root" "root ${PREFIX}/current/site;" "$RENDERED_VHOST"
else
  BAD "rendered vhost snippet missing"
fi
printf '   ---- install.sh output (first 40 lines) ----\n'
sed -n '1,40p' "$WORK/install1.out" | sed 's/^/   /'

# =========================================================================== 3. idempotence
NOTE "3. re-running install.sh changes nothing and keeps the state dir"
printf 'marker-%s\n' "$(date +%s)" > "${STATE_DIR}/selftest-marker"
SEED_BEFORE="$(sed -n 's/^ORG_SIGNING_SEED_HEX=//p' "$ENV_FILE")"
"$INSTALL" "${install_args[@]}" --release-id selftest-1 > "$WORK/install2.out" 2>&1
expect "second install exits 0" 0 "$?"
expect_line "state dir reported as left alone" 'exists — left exactly as it is' "$WORK/install2.out"
expect_line "env file reported as kept" 'kept as it is \(never regenerated\)' "$WORK/install2.out"
expect_line "the re-run makes no desk credential change in env" 'desk credential source: --desk-secret-file' "$WORK/install2.out"
expect_line "the re-run cannot provision without a service" 'provision-desk --desk-secret-file' "$WORK/install2.out"
if [ -f "${STATE_DIR}/selftest-marker" ]; then OK "a file in the state dir survived the reinstall"; else BAD "the reinstall touched the state dir"; fi
SEED_AFTER="$(sed -n 's/^ORG_SIGNING_SEED_HEX=//p' "$ENV_FILE")"
if [ "$SEED_BEFORE" = "$SEED_AFTER" ]; then OK "the signing key was not rotated by the reinstall"; else BAD "the signing key changed on reinstall"; fi
if grep -qE '^release=selftest-1$' "${PREFIX}/selftest-1/RELEASE"; then OK "the existing release dir was reused, not rebuilt"; else BAD "release metadata changed"; fi

# =========================================================================== 4/5. service + verify
NOTE "4. the service runs and verify.sh passes every gate"
if start_service; then
  OK "the fixture service answers on ${BASE_URL}"
else
  BAD "the service did not start: $(tail -n 5 "$LOG_FILE" 2>/dev/null | tr '\n' ' ')"
fi
# The install order on a real host is: unit up -> provision -> gate. Same here.
"$INSTALL" --provision-desk --desk-secret-file "$DESK_SECRET_FILE" > "$WORK/provision.out" 2>&1
PROV_RC=$?
printf '   ---- install.sh --provision-desk ----\n'
sed 's/^/   /' "$WORK/provision.out"
printf '   ------------------------------------\n'
expect "install.sh --provision-desk exits 0" 0 "$PROV_RC"
expect_line "it minted the row through the service route" 'POST /org/v1/users|provisioned' "$WORK/provision.out"
expect_line "it proved the login" 'proven: POST /org/v1/session accepts the new password' "$WORK/provision.out"

run_verify --desk-secret-file "$DESK_SECRET_FILE"
VERIFY_RC=$?
printf '   ---- verify.sh output ----\n'
sed 's/^/   /' "$WORK/verify.out"
printf '   --------------------------\n'
expect "verify.sh exits 0 on a healthy install" 0 "$VERIFY_RC"
expect_line "gate: liveness"        'PASS liveness'        "$WORK/verify.out"
expect_line "gate: session-401"     'PASS session-401'     "$WORK/verify.out"
expect_line "gate: device-enroll"   'PASS device-enroll'   "$WORK/verify.out"
expect_line "gate: frame-bad-signature" 'PASS frame-bad-signature' "$WORK/verify.out"
expect_line "gate: desk-html"       'PASS desk-html'       "$WORK/verify.out"
expect_line "gate: state-dir"       'PASS state-dir'       "$WORK/verify.out"
expect_line "gate: no-secret-argv"  'PASS no-secret-argv'  "$WORK/verify.out"
expect_line "gate: no-secret-logs"  'PASS no-secret-logs'  "$WORK/verify.out"
expect_line "gate: vhost-static"    'PASS vhost-static'    "$WORK/verify.out"
expect_line "no gate failed"        '^   [0-9]+ passed, 0 failed' "$WORK/verify.out"

NOTE "5. provisioning is idempotent, and the desk roundtrip really works"
"$INSTALL" --provision-desk --desk-secret-file "$DESK_SECRET_FILE" > "$WORK/provision2.out" 2>&1
expect "a second --provision-desk exits 0" 0 "$?"
expect_line "the second run changes nothing" 'already signs in with that password \(no change\)' "$WORK/provision2.out"
expect_line "login -> 201 with a role and key_id" 'PASS desk-roundtrip' "$WORK/verify.out"
expect_line "read the desk feed with the session" 'PASS desk-read' "$WORK/verify.out"
expect_line "logout answers 204"                  'PASS desk-logout' "$WORK/verify.out"
expect_line "the logged-out token is refused"     'PASS desk-logout-revoked' "$WORK/verify.out"

# =========================================================================== 6. missing key
NOTE "6. DELIBERATE FAILURE — a signing seed removed from the env file"
ALT_ENV="${WORK}/org.env.no-seed"
(umask 077; grep -v '^ORG_SIGNING_SEED_HEX=' "$ENV_FILE" > "$ALT_ENV")
LINKUP_ORG_ENV="$ALT_ENV" run_verify --desk-secret-file "$DESK_SECRET_FILE"
RC=$?
printf '   ---- verify.sh output (failure by design) ----\n'
grep -E 'FAIL|passed,' "$WORK/verify.out" | sed 's/^/   /'
printf '   --------------------------------------------\n'
expect "verify.sh exits 1 when the signing key is missing" 1 "$RC"
expect_line "it fails the env-file gate, not a random one" 'FAIL +env-file' "$WORK/verify.out"

# =========================================================================== 7. loose env mode
NOTE "7. DELIBERATE FAILURE — org.env left readable by others"
chmod 644 "$ENV_FILE"
run_verify --desk-secret-file "$DESK_SECRET_FILE"
RC=$?
expect "verify.sh exits 1 on a world-readable env file" 1 "$RC"
expect_line "it names the mode problem" 'FAIL +env-file +mode 644' "$WORK/verify.out"
chmod 600 "$ENV_FILE"

# =========================================================================== 8. service down
NOTE "8. DELIBERATE FAILURE — the service is not running"
stop_service
run_verify --desk-secret-file "$DESK_SECRET_FILE"
RC=$?
expect "verify.sh exits 1 with the service stopped" 1 "$RC"
expect_line "it fails service-active" 'FAIL +service-active' "$WORK/verify.out"
if start_service; then OK "service restarted for the rollback scenarios"; else BAD "could not restart the service"; fi
run_verify --desk-secret-file "$DESK_SECRET_FILE"
expect "verify.sh is green again" 0 "$?"

# =========================================================================== 9. rollback
NOTE "9. a second release, then rollback.sh"
"$INSTALL" "${install_args[@]}" --release-id selftest-2 > "$WORK/install3.out" 2>&1
expect "installing a second release exits 0" 0 "$?"
if [ "$(readlink -f "$PREFIX/current")" = "${PREFIX}/selftest-2" ]; then OK "current -> selftest-2"; else BAD "current did not move to selftest-2"; fi
"$ROLLBACK" --dry-run > "$WORK/rollback-dry.out" 2>&1
expect "rollback --dry-run exits 0" 0 "$?"
expect_line "dry-run names the target release" 'to   : selftest-1' "$WORK/rollback-dry.out"
expect_line "dry-run promises the state dir is untouched" 'untouched \(org.db' "$WORK/rollback-dry.out"
if [ "$(readlink -f "$PREFIX/current")" = "${PREFIX}/selftest-2" ]; then
  OK "rollback --dry-run changed nothing"
else
  BAD "rollback --dry-run moved the symlink"
fi
"$ROLLBACK" > "$WORK/rollback.out" 2>&1
expect "rollback exits 0" 0 "$?"
if [ "$(readlink -f "$PREFIX/current")" = "${PREFIX}/selftest-1" ]; then OK "current -> selftest-1 after the rollback"; else BAD "rollback did not return to selftest-1"; fi
if [ -f "${STATE_DIR}/selftest-marker" ]; then OK "state dir survived the rollback (marker intact)"; else BAD "the rollback disturbed the state dir"; fi
if [ -f "$ENV_FILE" ]; then OK "org.env survived the rollback (no re-keying)"; else BAD "org.env disappeared"; fi
run_verify --desk-secret-file "$DESK_SECRET_FILE"
expect "the rolled-back release passes the gate" 0 "$?"
"$ROLLBACK" --list > "$WORK/rollback-list.out" 2>&1
expect "rollback --list exits 0" 0 "$?"
expect_line "--list marks the current release" '-> selftest-1' "$WORK/rollback-list.out"
expect_line "--list shows the other release too" 'selftest-2' "$WORK/rollback-list.out"
"$ROLLBACK" --to does-not-exist > "$WORK/rollback-bad.out" 2>&1
expect "rollback refuses an unknown release" 1 "$?"
expect_line "it says why" 'is not under' "$WORK/rollback-bad.out"

# =========================================================================== 11. clean host
NOTE "11. install.sh creates the service account on a host that has never had it"
# The G1 defect this closes: the kit's first `install -d -o linkup-org` died with
# `install: invalid user 'linkup-org'` on a fresh container, and the self-test could not see it
# because it runs as the current user, on a host that already had the account.
#
# The check itself lives in deploy/org/selftest/clean-host-install.sh so it is one command for an
# operator too: it re-executes itself under `unshare` with the subordinate id range useradd needs
# and runs the REAL installer as uid 0 against a clean /etc (no linkup-org user, no group).
# Exit 77 there means "cannot run here" and carries the reason — a SKIP, never a pass.
CLEAN_OUT="$("${KIT_DIR}/selftest/clean-host-install.sh" "$SOURCE" "$PORT" 2>&1)"
CLEAN_RC=$?
while IFS= read -r line; do
  case "$line" in
    "RESULT ok "*)  OK "${line#RESULT ok }" ;;
    "RESULT bad "*) BAD "${line#RESULT bad }" ;;
    SKIP-UNSUPPORTED*|SKIP-*) INFO "${line#SKIP-UNSUPPORTED: }" ;;
    INSTALL1*|INSTALL2*) : ;;   # installer output is only interesting when something failed
    "") : ;;
    *) INFO "$line" ;;
  esac
done <<EOF_CLEAN
$CLEAN_OUT
EOF_CLEAN
if [ "$CLEAN_RC" -eq 77 ]; then
  INFO "SKIP: the clean-host check cannot run here (reason above); run it by hand on any host with"
  INFO "      user namespaces, or as root on a fresh container:"
  INFO "      deploy/org/selftest/clean-host-install.sh \$PWD 18790"
elif [ "$CLEAN_RC" -ne 0 ]; then
  BAD "the clean-host check exited ${CLEAN_RC}: installer output follows"
  printf '%s\n' "$CLEAN_OUT" | sed -n 's/^INSTALL[12] /   /p' | sed -n '1,40p'
fi

# =========================================================================== 12. firewall
NOTE "12. the shipped nftables guard is real (negative test in a throwaway netns)"
"$KIT_DIR/firewall-test.sh" > "$WORK/firewall.out" 2>&1
FW_RC=$?
printf '   ---- firewall-test.sh ----\n'
grep -E 'PASS|FAIL|SKIP|passed,' "$WORK/firewall.out" | sed 's/^/   /'
printf '   --------------------------\n'
expect "firewall-test.sh exits 0" 0 "$FW_RC"
expect_line "the port answered loopback (allowed source)" 'PASS allowed-source' "$WORK/firewall.out"
expect_line "a non-allowlisted source was REJECTED"        'PASS negative'       "$WORK/firewall.out"
expect_line "an allowlisted proxy source got through"      'PASS proxy-source'   "$WORK/firewall.out"

# =========================================================================== 13. bind parameter
NOTE "13. --bind/--upstream are parameters and verify.sh gates the split deploy"
SPLIT_ROOT="${WORK}/split-root"
SPLIT_PORT=$((PORT + 100))
LINKUP_ORG_ROOT="$SPLIT_ROOT" "$INSTALL" --source "$SOURCE" --no-systemd --port "$SPLIT_PORT" \
  --bind 0.0.0.0 --upstream 192.168.100.38 --allow-unguarded-bind --payload organizer-web \
  --with deploy/org/selftest --service-entry deploy/org/selftest/contract-fixture-server.mjs \
  --release-id split-1 > "$WORK/split-install.out" 2>&1
expect "install.sh --bind 0.0.0.0 --upstream ... --allow-unguarded-bind exits 0" 0 "$?"
expect_line "the opt-in is loud, not silent: it warns on stderr" 'warn --allow-unguarded-bind' "$WORK/split-install.out"
SPLIT_ENV="${SPLIT_ROOT}/etc/linkup-org/org.env"
SPLIT_REL="${SPLIT_ROOT}/opt/linkup-org"
if grep -qE '^ORG_HOST=0\.0\.0\.0$' "$SPLIT_ENV" 2>/dev/null; then
  OK "org.env records the parameterised bind: ORG_HOST=0.0.0.0"
else
  BAD "org.env did not record ORG_HOST=0.0.0.0 ($(grep -E '^ORG_HOST=' "$SPLIT_ENV" 2>/dev/null))"
fi
if grep -qE '^vhost_upstream=192\.168\.100\.38$' "${SPLIT_REL}/split-1/RELEASE" 2>/dev/null; then
  OK "RELEASE records the vhost upstream (192.168.100.38) — verify.sh reads it back"
else
  BAD "RELEASE carries no vhost_upstream=192.168.100.38"
fi
SPLIT_VHOST="${SPLIT_REL}/split-1/kit/nginx/linkup-org.locations.rendered.conf"
if grep -q "proxy_pass http://192.168.100.38:${SPLIT_PORT};" "$SPLIT_VHOST" 2>/dev/null; then
  OK "the rendered vhost proxies to the org host, not to 127.0.0.1"
else
  BAD "the rendered vhost does not proxy to 192.168.100.38:${SPLIT_PORT}"
fi
LINKUP_ORG_ROOT="$SPLIT_ROOT" "$VERIFY" --mode process --base-url "http://127.0.0.1:${SPLIT_PORT}" \
  --pid-file "$WORK/none.pid" > "$WORK/split-verify.out" 2>&1
expect_line "verify.sh accepts the split deploy's vhost" 'PASS +vhost-static' "$WORK/split-verify.out"
expect_line "verify.sh reports the bind as a gated configuration, not a deviation by name" \
  'WARN +bind-guard +ORG_HOST=0\.0\.0\.0' "$WORK/split-verify.out"
expect_line "the old ORG_HOST-is-not-loopback warning is gone" 'is not loopback-only; nginx is the only front door' \
  "$WORK/split-verify.out" absent
LINKUP_ORG_ROOT="$SPLIT_ROOT" "$INSTALL" --source "$SOURCE" --no-systemd --bind nonsense \
  > "$WORK/split-bad.out" 2>&1
expect "install.sh refuses a non-address --bind" 1 "$?"
expect_line "it says what it wants" 'must be an IPv4 or IPv6 literal' "$WORK/split-bad.out"

# --- 13a. the guard must be in front of the port BEFORE the unit starts ----------------------
# The MED defect: install.sh printed "nothing is exposed yet: apply the shipped guard" as a
# `note` and then started the unit with --bind 0.0.0.0 anyway, so from the first second the desk
# answered anything that could route to the port — until an operator remembered `nft -f`. The
# note is a refusal now. The two ways through it are checks as well, because a gate that refused
# everything would also look green here.
GUARD_ROOT="${WORK}/guard-root"
GUARD_CMD=("$INSTALL" --source "$SOURCE" --no-systemd --port "$SPLIT_PORT" --bind 0.0.0.0
           --payload organizer-web --with deploy/org/selftest
           --service-entry deploy/org/selftest/contract-fixture-server.mjs)

LINKUP_ORG_ROOT="$GUARD_ROOT" "${GUARD_CMD[@]}" --release-id guard-1 > "$WORK/guard-refuse.out" 2>&1
expect "install.sh REFUSES --bind 0.0.0.0 while inet linkup_org_guard is not loaded" 1 "$?"
expect_line "the refusal names the exact flag that overrides it" '--allow-unguarded-bind' "$WORK/guard-refuse.out"
expect_line "the refusal says what to do instead: load the guard, then re-run" \
  'sudo nft -f deploy/org/nftables/linkup-org.nft' "$WORK/guard-refuse.out"
if [ -e "$GUARD_ROOT" ]; then
  BAD "the refusal still created ${GUARD_ROOT}: it must stop before anything is written"
else
  OK "the refusal wrote nothing (no release tree, no org.env, no unit) and started nothing"
fi
printf '   ---- install.sh refusal (by design) ----\n'
sed 's/^/   /' "$WORK/guard-refuse.out"
printf '   ----------------------------------------\n'

# The gate keys on the guard, not on the word "non-loopback": with the table loaded for this port
# the same command goes through. `nft` is stubbed for those two (reading a real ruleset needs
# root); deploy/org/firewall-test.sh is the check that loads the real file into a real namespace.
write_nft_stub() { # $1 = the port whose guard the stub reports
  mkdir -p "${WORK}/nft-stub/$1"
  cat > "${WORK}/nft-stub/$1/nft" <<EOF
#!/bin/sh
[ "\$2 \$3 \$4" = "table inet linkup_org_guard" ] || exit 1
cat <<'NFTTABLE'
table inet linkup_org_guard {
	chain input {
		tcp dport $1 ip saddr @org_proxies accept
		tcp dport $1 reject with tcp reset
	}
}
NFTTABLE
EOF
  chmod +x "${WORK}/nft-stub/$1/nft"
}
write_nft_stub "$SPLIT_PORT"
PATH="${WORK}/nft-stub/${SPLIT_PORT}:$PATH" LINKUP_ORG_ROOT="$GUARD_ROOT" "${GUARD_CMD[@]}" \
  --release-id guard-2 > "$WORK/guard-loaded.out" 2>&1
expect "the same command is let through when the guard is ALREADY loaded for the port" 0 "$?"
expect_line "it reports the loaded guard instead of the window" \
  "the guard for port ${SPLIT_PORT} is already loaded" "$WORK/guard-loaded.out"

# A guard for a different port guards nothing: the shipped file defaults to ORG_PORT 8788.
write_nft_stub 8788
PATH="${WORK}/nft-stub/8788:$PATH" LINKUP_ORG_ROOT="${WORK}/guard-root-b" "${GUARD_CMD[@]}" \
  --release-id guard-3 > "$WORK/guard-wrong-port.out" 2>&1
expect "a loaded guard that does not cover the port is refused too" 1 "$?"
expect_line "it says the table is loaded but covers another port" \
  "does not cover port ${SPLIT_PORT}" "$WORK/guard-wrong-port.out"

# --- 13b. an IPv6 --upstream is an authority, so it is bracketed in proxy_pass ---------------
# `--upstream ::1` used to render `proxy_pass http://::1:PORT`, which is not a URL (RFC 3986
# §3.2.2 wants the brackets) and which nginx rejects. IPv4 must stay byte-identical, so both
# directions are pinned — a fix that bracketed everything would break the assert below.
V6_ROOT="${WORK}/v6-root"
LINKUP_ORG_ROOT="$V6_ROOT" "$INSTALL" --source "$SOURCE" --no-systemd --port "$SPLIT_PORT" \
  --upstream ::1 --payload organizer-web --with deploy/org/selftest \
  --service-entry deploy/org/selftest/contract-fixture-server.mjs --release-id v6-1 \
  > "$WORK/v6-install.out" 2>&1
expect "install.sh --upstream ::1 (an IPv6 literal) exits 0" 0 "$?"
V6_VHOST="${V6_ROOT}/opt/linkup-org/v6-1/kit/nginx/linkup-org.locations.rendered.conf"
if grep -qF "proxy_pass http://[::1]:${SPLIT_PORT};" "$V6_VHOST" 2>/dev/null; then
  OK "the rendered vhost brackets the IPv6 upstream: proxy_pass http://[::1]:${SPLIT_PORT};"
else
  BAD "the IPv6 upstream is not bracketed: $(grep -m1 proxy_pass "$V6_VHOST" 2>/dev/null)"
fi
expect_line "no unbracketed IPv6 authority is rendered anywhere" 'proxy_pass http://::1:' "$V6_VHOST" absent
if grep -qE '^vhost_upstream=\[::1\]$' "${V6_ROOT}/opt/linkup-org/v6-1/RELEASE" 2>/dev/null; then
  OK "RELEASE records the bracketed authority ([::1]) that verify.sh compares"
else
  BAD "RELEASE does not record vhost_upstream=[::1]"
fi
LINKUP_ORG_ROOT="$V6_ROOT" "$VERIFY" --mode process --base-url "http://127.0.0.1:${SPLIT_PORT}" \
  --pid-file "$WORK/none.pid" > "$WORK/v6-verify.out" 2>&1
expect_line "verify.sh accepts the bracketed IPv6 upstream (the gate compares it literally)" \
  'PASS +vhost-static' "$WORK/v6-verify.out"
if grep -qF "proxy_pass http://192.168.100.38:${SPLIT_PORT};" "$SPLIT_VHOST" 2>/dev/null \
   && ! grep -qF 'proxy_pass http://[192' "$SPLIT_VHOST"; then
  OK "the IPv4 upstream is byte-identical and unbracketed (proxy_pass http://192.168.100.38:${SPLIT_PORT};)"
else
  BAD "the IPv4 upstream render changed: $(grep -m1 proxy_pass "$SPLIT_VHOST" 2>/dev/null)"
fi

# =========================================================================== summary
stop_service
NOTE "result"
printf '   %s self-test checks passed, %s failed\n' "$PASSED" "$FAILED"
if [ "$FAILED" -gt 0 ]; then
  printf '   the kit is NOT proven: fix the failures above\n'
  exit 1
fi
printf '   the kit installs, verifies (twice green), rolls back, and fails loudly when it should\n'
exit 0
