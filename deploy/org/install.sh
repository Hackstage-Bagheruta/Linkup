#!/usr/bin/env bash
# LinkUp organizer backend installer — the one operator command.
#
# Contract: docs/ops/ORGANIZER-PLATFORM.md v1.2 (frozen route list §5/§6) on branch
# docs/organizer-platform-spec-e4 @ 4cdb2dc (or newer). Operator doc: docs/ops/ORG-DEPLOY.md.
#
# What it does, in one idempotent pass (and prints every change it makes):
#   ${PREFIX}/<release-id>/   immutable release payload (server/, core/, desk site/, kit/, docs/)
#   ${PREFIX}/current         symlink -> <release-id>  (rollback.sh flips it back)
#   ${STATE_DIR}              created ONCE; never chowned, cleaned or removed afterwards
#   ${ETC_DIR}/org.env        0600, generated if absent, NEVER rewritten unless asked
#   ${UNIT_FILE}              systemd unit rendered from linkup-org.service.in
#   <release>/kit/nginx/…rendered.conf    the vhost snippet to paste, with this port/site
#
# It never edits a live nginx vhost, never touches anything outside those paths, and makes
# no network calls. Re-running is safe: every step reports ok / unchanged / would.
#
# Usage:
#   sudo deploy/org/install.sh              # install or update in place
#   sudo deploy/org/install.sh --dry-run    # print every action, change nothing, need no root
#        deploy/org/install.sh --preflight  # prerequisites only, print PASS/FAIL, change nothing
#   sudo deploy/org/install.sh --release-id org-attempt-2 --source /tmp/org-backend
#   sudo deploy/org/install.sh --seed-file /root/org-seed.hex --desk-secret-file /root/desk.txt
#   sudo deploy/org/install.sh --provision-desk       # (re)provision the desk user only
#   sudo deploy/org/install.sh --rotate-desk-secret   # new desk password (printed once)
#   sudo deploy/org/install.sh --rotate-key          # new signing seed: re-key every phone
#        deploy/org/install.sh --no-systemd          # payload + env only (staging, self-test)
#   sudo nft -f deploy/org/nftables/linkup-org.nft  # the guard, FIRST
#   sudo deploy/org/install.sh --bind 0.0.0.0 --upstream 192.168.100.38
#                                                    # split containers: bind every address,
#                                                    #   proxy to the org host's IP
#   sudo deploy/org/install.sh --bind 0.0.0.0 --allow-unguarded-bind
#                                                    # the same, accepting the open window
#
# Bind: ORG_HOST is a parameter (--bind ADDR, default 127.0.0.1 = loopback only). Use a
# non-loopback address only when something in another container has to reach the port. Such a
# bind is REFUSED while the shipped guard, deploy/org/nftables/linkup-org.nft, is not already
# loaded: with the guard the port answers loopback plus the proxy sources and nothing else,
# without it the port answers the world — so the installer will not open that window by
# accident. Load the guard first and re-run; --allow-unguarded-bind accepts the window by name
# and warns instead. deploy/org/firewall-test.sh proves the guard (allowed source connects,
# everything else rejected).
# --upstream is the address the rendered nginx snippet proxies to; it defaults to the bind
# address when that is a loopback address, otherwise to 127.0.0.1 plus a note (a wildcard
# bind is not something nginx can connect to). An IPv6 literal is rendered bracketed —
# --upstream ::1 becomes proxy_pass http://[::1]:8788 — because http://::1:8788 is not a URL.
#
# Account: the service runs as a dedicated system user (default linkup-org, --user to change
# it). install.sh creates that user and group when they are missing and leaves an existing
# account exactly as it is; the self-test proves it on a host that never had the account.
#
# Keys: an existing org.env is authoritative and is never rewritten, except with --rotate-key
# / --rotate-desk-secret / an explicit --port or --bind. Without a seed source a fresh Ed25519
# seed is generated. Seeds and passwords are passed through the ENVIRONMENT only — never argv.
#
# The desk password is not an env var: the installer provisions the desk user through the
# service itself (POST /org/v1/users with the ORG_DESK_TOKEN bootstrap bearer), so the scrypt
# hash is minted with the server's pinned constants (RUNBOOK §D5) and lands where the service
# reads it — an org_users row. The printed password is never stored.
#
# Exit: 0 installed/unchanged, 1 refused or failed, 2 bad usage.
set -euo pipefail

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/org/lib.sh
. "${KIT_DIR}/lib.sh"

MODE=install
SOURCE=""
RELEASE_ID=""
SERVICE_ENTRY="server/org/server.mjs"
PAYLOAD="server core organizer-web fixtures"
WITH_PATHS=()
SEED_FILE=""
SEED_HEX_ARG=""
ROTATE_KEY=0
DESK_SECRET_FILE=""
ROTATE_DESK_SECRET=0
DESK_USER="lead"
KEY_ID="1"
PORT_ARG=""
BIND_ARG=""
UPSTREAM_ARG=""
BIND_ARG_GIVEN=0
ALLOW_UNGUARDED_BIND=0
SERVICE_USER="linkup-org"
SERVICE_GROUP="linkup-org"
DO_SYSTEMD=auto

usage() { sed -n '2,61p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE=dry-run ;;
    --preflight) MODE=preflight ;;
    --source) SOURCE="${2:?--source needs a directory}"; shift ;;
    --release-id) RELEASE_ID="${2:?--release-id needs a value}"; shift ;;
    --service-entry) SERVICE_ENTRY="${2:?--service-entry needs a path}"; shift ;;
    --payload) PAYLOAD="${2:?--payload needs a list}"; shift ;;
    --with) WITH_PATHS+=("${2:?--with needs a path}"); shift ;;
    --seed-file) SEED_FILE="${2:?--seed-file needs a path}"; shift ;;
    --seed-hex) SEED_HEX_ARG="${2:?--seed-hex needs a value}"; shift ;;
    --rotate-key) ROTATE_KEY=1 ;;
    --desk-secret-file) DESK_SECRET_FILE="${2:?--desk-secret-file needs a path}"; shift ;;
    --provision-desk) MODE=provision-desk ;;
    --rotate-desk-secret) ROTATE_DESK_SECRET=1 ;;
    --desk-user) DESK_USER="${2:?--desk-user needs a value}"; shift ;;
    --key-id) KEY_ID="${2:?--key-id needs 1..8}"; shift ;;
    --port) PORT_ARG="${2:?--port needs a value}"; shift ;;
    --bind|--host) BIND_ARG="${2:?--bind needs an address, e.g. 0.0.0.0}"; BIND_ARG_GIVEN=1; shift ;;
    --upstream) UPSTREAM_ARG="${2:?--upstream needs an address, e.g. the org host IP}"; shift ;;
    --allow-unguarded-bind) ALLOW_UNGUARDED_BIND=1 ;;
    --user) SERVICE_USER="${2:?--user needs a value}"; shift ;;
    --group) SERVICE_GROUP="${2:?--group needs a value}"; shift ;;
    --systemd) DO_SYSTEMD=yes ;;
    --no-systemd) DO_SYSTEMD=no ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'unknown argument: %s (try --help)\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

SRC="${SOURCE:-$(cd -- "${KIT_DIR}/../.." && pwd)}"
[ -d "$SRC" ] || die "--source ${SRC} is not a directory"
SRC="$(cd -- "$SRC" && pwd)"

# A throwaway install root can never use the real systemd or the real service account.
if [ "$ROOT" != "/" ]; then
  if [ "$DO_SYSTEMD" = auto ]; then DO_SYSTEMD=no; fi
  if [ "$SERVICE_USER" = "linkup-org" ]; then SERVICE_USER="$(id -un)"; SERVICE_GROUP="$(id -gn)"; fi
fi
if [ "$DO_SYSTEMD" = auto ]; then DO_SYSTEMD=yes; fi

# --------------------------------------------------------------------------- release id
if [ -z "$RELEASE_ID" ]; then
  if git -C "$SRC" rev-parse --short=12 HEAD >/dev/null 2>&1; then
    RELEASE_ID="$(git -C "$SRC" rev-parse --short=12 HEAD)"
  else
    RELEASE_ID="$(date -u +%Y%m%dT%H%M%SZ)"
  fi
fi
case "$RELEASE_ID" in
  */*|.*|"") die "--release-id must be a single path segment (got '${RELEASE_ID}')" ;;
esac

REL_DIR="${PREFIX}/${RELEASE_ID}"
SITE_ROOT="${PREFIX}/current/site"
NODE_BIN="$(command -v node || true)"
CHANGED=0

require_root() {
  if [ "$ROOT" != "/" ]; then return 0; fi
  if [ "$(id -u)" -eq 0 ]; then return 0; fi
  # --dry-run only prints: every mutating step goes through run()/do_*(), which print "would:"
  # instead of executing. It reads ${ENV_FILE} and the service account, which needs no root.
  # Without this, the documented `deploy/org/install.sh --dry-run` died on the real / with
  # "must run as root" — the one command an operator reaches for before sudo.
  if [ "$MODE" = dry-run ]; then return 0; fi
  die "must run as root for a real install: sudo deploy/org/install.sh   (or --dry-run / --preflight)"
}

# ---------------------------------------------------------------- service account
# install(1) below is called with -o/-g ${SERVICE_USER} and the unit runs as that user, but
# nothing used to create it: on a container that had never run this kit the first real install
# died at the first `install -d -o linkup-org` with `install: invalid user 'linkup-org'`
# (task 847baae3 G1). Creation is idempotent and additive — an account that already exists is
# reported and never modified, so re-running on a host that has it changes nothing.
nologin_path() { command -v nologin 2>/dev/null || printf '/usr/sbin/nologin'; }

service_account_hint() {
  printf 'groupadd --system %s && useradd --system --gid %s --home-dir %s --no-create-home --shell %s %s' \
    "$SERVICE_GROUP" "$SERVICE_GROUP" "$STATE_DIR" "$(nologin_path)" "$SERVICE_USER"
}

ensure_service_account() {
  if [ "$ROOT" != "/" ]; then
    note "throwaway install root ${ROOT}: no service account is created (this run owns the tree as $(id -un))"
    return 0
  fi
  if [ "$SERVICE_USER" = "$(id -un)" ]; then
    note "service user ${SERVICE_USER} is the current user: nothing to create"
    return 0
  fi
  if [ "$MODE" = dry-run ]; then
    if getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
      printf '   would: leave the existing group %s as it is\n' "$SERVICE_GROUP"
    else
      printf '   would: groupadd --system %s\n' "$SERVICE_GROUP"
    fi
    if getent passwd "$SERVICE_USER" >/dev/null 2>&1; then
      printf '   would: leave the existing user %s as it is\n' "$SERVICE_USER"
    else
      printf '   would: useradd --system --gid %s --home-dir %s --no-create-home --shell %s %s\n' \
        "$SERVICE_GROUP" "$STATE_DIR" "$(nologin_path)" "$SERVICE_USER"
    fi
    return 0
  fi
  if getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
    ok "group ${SERVICE_GROUP} exists (gid $(getent group "$SERVICE_GROUP" | cut -d: -f3)), left as it is"
  else
    command -v groupadd >/dev/null 2>&1 || die "groupadd not found: create the service account by hand, then re-run:
   $(service_account_hint)"
    groupadd --system "$SERVICE_GROUP"
    CHANGED=$((CHANGED + 1))
    ok "created the system group ${SERVICE_GROUP}"
  fi
  if getent passwd "$SERVICE_USER" >/dev/null 2>&1; then
    ok "user ${SERVICE_USER} exists (uid $(id -u "$SERVICE_USER"), shell $(getent passwd "$SERVICE_USER" | cut -d: -f7)), left as it is"
  else
    command -v useradd >/dev/null 2>&1 || die "useradd not found: create the service account by hand, then re-run:
   $(service_account_hint)"
    useradd --system --gid "$SERVICE_GROUP" --home-dir "$STATE_DIR" --no-create-home \
      --shell "$(nologin_path)" "$SERVICE_USER"
    CHANGED=$((CHANGED + 1))
    ok "created the system user ${SERVICE_USER} (uid $(id -u "$SERVICE_USER"), no login shell, no home directory created)"
  fi
}

# Provision the desk user through the service. Returns 0 when the credential is known to work
# (either it already did, or it was just minted), 1 when it could not be proven.
# $1 secret, $2 base url, $3 bootstrap bearer, $4 attempts (default 20)
provision_desk() {
  local secret="$1" base="$2" tok="$3" tries="${4:-20}" i code body_file ver
  body_file="$(umask 077; mktemp)"
  printf '{"secret":"%s"}' "$secret" > "$body_file"
  # 1. Does the credential already work? Then this run changes nothing.
  for i in $(seq 1 "$tries"); do
    http_req POST "${base}/org/v1/session" -H 'content-type: application/json' --data-binary "@${body_file}"
    case "$HTTP_CODE" in
      201|200)
        rm -f "$body_file"
        ok "desk user ${DESK_USER} already signs in with that password (no change)"
        return 0
        ;;
      000) sleep 0.5 ;;
      *) break ;;
    esac
  done
  # 2. Mint the row with the service's own scrypt constants (§9 row 25 / RUNBOOK §D5 pin).
  body_file2="$(umask 077; mktemp)"
  printf '{"username":"%s","password":"%s","role":"%s"}' "$DESK_USER" "$secret" "$DESK_USER" > "$body_file2"
  for i in $(seq 1 "$tries"); do
    http_req POST "${base}/org/v1/users" -H 'content-type: application/json' \
      -H "authorization: Bearer ${tok}" --data-binary "@${body_file2}"
    case "$HTTP_CODE" in
      204|200|201) break ;;
      000) sleep 0.5 ;;
      *) break ;;
    esac
  done
  case "$HTTP_CODE" in
    204|200|201)
      ok "desk user ${DESK_USER} provisioned (scrypt row in org.db, constants from the service)"
      ;;
    401)
      rm -f "$body_file" "$body_file2"
      warn "POST /org/v1/users -> 401: the ORG_DESK_TOKEN bootstrap bearer in ${ENV_FILE} is not valid for this database (it is seeded at service start; a rotated token only exists after a restart)"
      return 1
      ;;
    400)
      ver="$(json_error "$HTTP_BODY")"
      rm -f "$body_file" "$body_file2"
      warn "POST /org/v1/users -> 400 ${ver} (username 3..48 chars, password >= 12 chars, role organizer|lead)"
      return 1
      ;;
    404)
      rm -f "$body_file" "$body_file2"
      warn "POST /org/v1/users -> 404: this build does not serve the provisioning route (older server/org); provision the row by hand, see RUNBOOK §D5"
      return 1
      ;;
    *)
      rm -f "$body_file" "$body_file2"
      warn "POST /org/v1/users -> ${HTTP_CODE:-000} $(json_error "$HTTP_BODY"): could not provision the desk user on ${base}"
      return 1
      ;;
  esac
  # 3. Prove it: a login with the password we just set.
  for i in $(seq 1 "$tries"); do
    http_req POST "${base}/org/v1/session" -H 'content-type: application/json' --data-binary "@${body_file}"
    case "$HTTP_CODE" in
      201|200)
        rm -f "$body_file" "$body_file2"
        ok "proven: POST /org/v1/session accepts the new password"
        return 0
        ;;
      000|429) sleep 0.5 ;;
      *) break ;;
    esac
  done
  rm -f "$body_file" "$body_file2"
  warn "the desk user was written but the login proof answered ${HTTP_CODE:-000} $(json_error "$HTTP_BODY") — check the service log"
  return 1
}

# ---------------------------------------------------------------- provision-only mode
# POST /org/v1/users is the documented way to mint a desk credential (server-side scrypt, our
# constants). It needs a running service, which is why this is also callable on its own:
#  - after a non-systemd install (staging, the self-test): install.sh --provision-desk
#  - to replace a lost password:                          install.sh --provision-desk --rotate-desk-secret
if [ "$MODE" = provision-desk ]; then
  PROV_PORT="${PORT_ARG:-$(env_value ORG_PORT || true)}"
  PROV_PORT="${PROV_PORT:-$DEFAULT_PORT}"
  PROV_TOKEN="$(env_value ORG_DESK_TOKEN || true)"
  PROV_SECRET=""
  if [ -n "$DESK_SECRET_FILE" ]; then
    [ -r "$DESK_SECRET_FILE" ] || die "--desk-secret-file ${DESK_SECRET_FILE} is not readable"
    PROV_SECRET="$(tr -d '\r\n' < "$DESK_SECRET_FILE")"
    if [ "${#PROV_SECRET}" -lt 12 ]; then die "the desk secret must be at least 12 characters (the service enforces the same minimum)"; fi
  else
    die "install.sh --provision-desk needs --desk-secret-file: the plaintext cannot be recovered from org.env"
  fi
  [ -n "$PROV_TOKEN" ] || die "no ORG_DESK_TOKEN in ${ENV_FILE}: POST /org/v1/users needs the bootstrap lead bearer"
  say "provisioning the desk user (POST /org/v1/users on http://127.0.0.1:${PROV_PORT})"
  if provision_desk "$PROV_SECRET" "http://127.0.0.1:${PROV_PORT}" "$PROV_TOKEN"; then
    exit 0
  fi
  exit 1
fi

# Ownership flags. install(1) takes -o/-g, so they are passed as arrays and only when meaningful.
OWN=()
ROOT_OWN=()
if [ "$(id -u)" -eq 0 ] && [ "$ROOT" = "/" ]; then OWN=(-o "$SERVICE_USER" -g "$SERVICE_GROUP"); fi
if [ "$(id -u)" -eq 0 ]; then ROOT_OWN=(-o root -g root); fi

# Mutating command, or the same command prefixed with "would:" in --dry-run.
run() {
  if [ "$MODE" = dry-run ]; then
    printf '   would: %s\n' "$*"
    return 0
  fi
  "$@"
  CHANGED=$((CHANGED + 1))
}
# Directory / file installers that behave in --dry-run and tolerate an empty ownership array.
do_dir()  { local mode="$1"; shift; if [ "${#OWN[@]}" -gt 0 ]; then run install -d "${OWN[@]}" -m "$mode" "$@"; else run install -d -m "$mode" "$@"; fi; }
do_file() { local mode="$1"; local src="$2"; local dst="$3"; if [ "${#OWN[@]}" -gt 0 ]; then run install "${OWN[@]}" -m "$mode" "$src" "$dst"; else run install -m "$mode" "$src" "$dst"; fi; }
do_env_dir() { local mode="$1"; shift; if [ "${#ROOT_OWN[@]}" -gt 0 ]; then run install -d "${ROOT_OWN[@]}" -m "$mode" "$@"; else run install -d -m "$mode" "$@"; fi; }
do_env_file() { local mode="$1"; local src="$2"; local dst="$3"; if [ "${#ROOT_OWN[@]}" -gt 0 ]; then run install "${ROOT_OWN[@]}" -m "$mode" "$src" "$dst"; else run install -m "$mode" "$src" "$dst"; fi; }

# =========================================================================== preflight
say "preflight"
note "install root : ${ROOT}"
note "prefix       : ${PREFIX}"
note "state dir    : ${STATE_DIR}"
note "env file     : ${ENV_FILE}"
note "unit file    : ${UNIT_FILE}"
note "systemd      : ${DO_SYSTEMD}"
note "source tree  : ${SRC}"
note "release id   : ${RELEASE_ID}"
note "service entry: ${SERVICE_ENTRY}"

for p in $PAYLOAD ${WITH_PATHS[@]+"${WITH_PATHS[@]}"}; do
  [ -e "${SRC}/${p}" ] || die "payload path missing from the source tree: ${SRC}/${p}"
done
if [ ! -f "${SRC}/${SERVICE_ENTRY}" ]; then
  cat >&2 <<EOF
   FAIL the service entry ${SERVICE_ENTRY} is not in ${SRC}

   This tree does not carry the organizer backend, so there is nothing to run. Point the
   installer at a checkout that does (branch feat/org-backend as of this writing):

     git -C ${SRC} worktree add /tmp/org-backend feat/org-backend
     sudo deploy/org/install.sh --source /tmp/org-backend

   deploy/org/selftest.sh exercises the whole kit against a fixture instead.
EOF
  exit 1
fi
ok "payload present and the service entry ${SERVICE_ENTRY} exists"

[ -n "$NODE_BIN" ] || die "node not found: install Node.js >= 22 (the service uses node:sqlite)"
NODE_MAJOR="$("$NODE_BIN" -p 'process.versions.node.split(".")[0]')"
[ "$NODE_MAJOR" -ge 18 ] || die "node $("$NODE_BIN" -v) is too old: Node.js >= 22 required"
if "$NODE_BIN" -e 'require("node:sqlite")' >/dev/null 2>&1; then
  ok "node $("$NODE_BIN" -v) at ${NODE_BIN}, node:sqlite available"
elif [ "$SERVICE_ENTRY" = "server/org/server.mjs" ]; then
  die "node $("$NODE_BIN" -v) has no node:sqlite: server/org needs Node.js >= 22.5 (storage is SQLite WAL, contract §9 row 22)"
else
  warn "node $("$NODE_BIN" -v) has no node:sqlite (fine for a fixture entry, fatal for server/org)"
fi
if ! command -v curl >/dev/null 2>&1; then warn "curl not found: verify.sh needs it on this host"; fi
if ! command -v systemctl >/dev/null 2>&1 && [ "$DO_SYSTEMD" = yes ]; then
  warn "systemctl not found: the unit is written but not enabled"
fi
if ! command -v nginx >/dev/null 2>&1; then
  note "nginx not on this host: the vhost snippet is shipped, not test-loaded (paste it on the origin)"
fi
if [ "$ROOT" = "/" ]; then
  if getent passwd "$SERVICE_USER" >/dev/null 2>&1; then
    note "service account: ${SERVICE_USER} exists (uid $(id -u "$SERVICE_USER")) — left as it is"
  else
    note "service account: ${SERVICE_USER} is absent — install.sh creates the system user and group"
  fi
fi

case "$KEY_ID" in 1|2|3|4|5|6|7|8) ;; *) die "--key-id must be 1..8 (key_id 0 is self-signed and never signs desk artifacts, contract §3)" ;; esac
case "$DESK_USER" in ""|*" "*) die "--desk-user must be a non-empty name without spaces" ;; esac

if [ "$MODE" = preflight ]; then
  say "preflight complete (nothing was changed)"
  exit 0
fi

require_root

# =========================================================================== service account
say "service account (${SERVICE_USER}:${SERVICE_GROUP})"
ensure_service_account

# =========================================================================== existing env
EXISTING_SEED=""
EXISTING_PORT=""
EXISTING_HOST=""
if [ -f "$ENV_FILE" ]; then
  EXISTING_SEED="$(env_value ORG_SIGNING_SEED_HEX || true)"
  EXISTING_PORT="$(env_value ORG_PORT || true)"
  EXISTING_HOST="$(env_value ORG_HOST || true)"
  ENV_MODE="$(stat -c '%a' "$ENV_FILE")"
  case "$ENV_MODE" in
    600|400) ok "existing ${ENV_FILE} mode ${ENV_MODE}" ;;
    *) warn "existing ${ENV_FILE} mode ${ENV_MODE} exposes secrets; it is tightened to 0600 below" ;;
  esac
  if hex64 "${EXISTING_SEED:-}"; then
    ok "existing signing seed kept (configured key_id ${KEY_ID})"
  else
    warn "existing ${ENV_FILE} carries no usable ORG_SIGNING_SEED_HEX"
  fi
fi

PORT="${PORT_ARG:-${EXISTING_PORT:-$DEFAULT_PORT}}"
case "$PORT" in ''|*[!0-9]*) die "ORG_PORT must be numeric (got '${PORT}')" ;; esac
if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then die "ORG_PORT ${PORT} out of range"; fi

# --- bind address: a parameter, not a constant (task 847baae3 G2) -------------------
# A proxy in another container cannot reach 127.0.0.1, so the deploy had to hand-edit org.env
# and then verify.sh flagged the result by name. The default is still loopback (contract §4),
# so an all-in-one install is unchanged; a split deploy passes --bind and applies the guard
# that ships with the kit.
HOST="${BIND_ARG:-${EXISTING_HOST:-$DEFAULT_HOST}}"
if [ "$HOST" = "localhost" ]; then HOST="127.0.0.1"; fi
if ! printf '%s' "$HOST" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9a-fA-F:]+$'; then
  die "--bind/--host must be an IPv4 or IPv6 literal (got '${HOST}')"
fi
HOST_IS_LOOPBACK=0
case "$HOST" in 127.*|::1) HOST_IS_LOOPBACK=1 ;; esac

if [ -n "$UPSTREAM_ARG" ]; then
  UPSTREAM="$UPSTREAM_ARG"
  if ! printf '%s' "$UPSTREAM" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9a-fA-F:]+$|^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])$'; then
    die "--upstream must be an address or hostname (got '${UPSTREAM}')"
  fi
elif [ "$HOST_IS_LOOPBACK" = 1 ]; then
  UPSTREAM="127.0.0.1"
else
  UPSTREAM="127.0.0.1"
fi

# --- the vhost target is an authority, so an IPv6 literal must be bracketed (task 7e363987) ----
# `proxy_pass http://${UPSTREAM}:${PORT}` rendered `http://::1:8788` for `--upstream ::1`: not a
# URL at all (RFC 3986 §3.2.2 wants the brackets), so nginx rejects the snippet — and a bare
# `::1` reads just as well as host `:` port `:1`. Bracket it. IPv4 and hostnames are already
# unambiguous, come out byte-identical, and the self-test pins both directions.
case "$UPSTREAM" in
  *:*) UPSTREAM_HOST="[${UPSTREAM}]" ;;   # an IPv6 literal (::1, 2001:db8::5, fe80::1)
  *)   UPSTREAM_HOST="$UPSTREAM" ;;
esac

if [ "$HOST_IS_LOOPBACK" = 1 ]; then
  note "service listens on ${HOST}:${PORT} (loopback only, nginx terminates TLS)"
else
  # --- the guard comes BEFORE the bind -----------------------------------------------------
  # This block used to be three `note` lines saying "nothing is exposed yet: apply the shipped
  # guard" and then the unit was started anyway, so from the moment `systemctl restart` returned
  # the desk answered anything that could route to the port — a login page for a protest's
  # medical data — until somebody remembered `nft -f`. A note is not a gate. A non-loopback bind
  # is now REFUSED unless the table that guards the port is already loaded, or the operator
  # accepts the window by name with --allow-unguarded-bind. Silence was the bug.
  GUARD_TABLE="$(org_guard_table || true)"
  if org_guard_covers_port "$PORT" "$GUARD_TABLE"; then
    ok "service listens on ${HOST}:${PORT} — and the guard for port ${PORT} is already loaded"
    note "inet linkup_org_guard accepts loopback plus its proxy sources and rejects the rest;"
    note "prove that from another host while the desk is up: deploy/org/firewall-test.sh --target ${HOST}:${PORT}"
  elif [ "$ALLOW_UNGUARDED_BIND" = 1 ]; then
    ok "service listens on ${HOST}:${PORT} — reachable from another container (the split-deploy case)"
    warn "--allow-unguarded-bind: port ${PORT} answers anything that can route to it until the guard"
    warn "is loaded. Load it now, not later:"
    warn "   sudo nft -f deploy/org/nftables/linkup-org.nft        # set ORG_PORT + ORG_PROXIES first"
    warn "   sudo deploy/org/firewall-test.sh --target ${HOST}:${PORT}   # prove it"
  else
    {
      printf '\n   FAIL refusing to bind %s:%s: the guard for that port is not loaded\n' "$HOST" "$PORT"
      printf '        A non-loopback bind answers every network that can route to this host, and the\n'
      printf '        nftables table that keeps it to loopback-plus-proxy is NOT in the kernel now, so\n'
      printf '        the port would answer the world from the first second the unit runs. That window\n'
      printf '        is what this refuses to open: the install stops here — no release staged, %s\n' "$(basename "$ENV_FILE")"
      printf '        untouched, nothing enabled, started or listening.\n'
      printf '\n'
      printf '        Do one of these instead:\n'
      printf '          1. keep the front door on this host (the §4 default, nothing else to do):\n'
      printf '               sudo deploy/org/install.sh            # binds 127.0.0.1:%s\n' "$DEFAULT_PORT"
      printf '          2. load the guard FIRST, then re-run this exact command:\n'
      printf '               sudo nft -f deploy/org/nftables/linkup-org.nft\n'
      printf '               sudo deploy/org/firewall-test.sh --target %s:%s\n' "$HOST" "$PORT"
      printf '             (set define ORG_PORT to %s and define ORG_PROXIES to your proxy sources)\n' "$PORT"
      printf '          3. accept the window by name — add this flag to the command:\n'
      printf '               --allow-unguarded-bind\n'
      printf '             That flag is what overrides this refusal. The install then warns instead of\n'
      printf '             stopping, and port %s stays open until you load the guard.\n' "$PORT"
      printf '\n'
      if [ -n "$GUARD_TABLE" ]; then
        printf '        Why: inet linkup_org_guard IS loaded, but it does not cover port %s (or carries\n' "$PORT"
        printf '        no reject/drop). A guard for another port guards nothing: fix define ORG_PORT\n'
        printf '        and re-apply the file.\n'
      else
        printf '        Why: this run cannot see the table at all — reading it needs root + nft\n'
        printf '        (id -u = %s). A guard that cannot be checked is a guard that is not proven.\n' "$(id -u)"
      fi
      if [ "$BIND_ARG_GIVEN" = 0 ]; then
        printf '\n        Note: --bind was not passed; ORG_HOST=%s comes from %s.\n' "$HOST" "$ENV_FILE"
        printf '        Pass --bind 127.0.0.1 to go back to loopback-only.\n'
      fi
      if [ "$MODE" = dry-run ]; then
        printf '\n        (--dry-run: nothing was changed — the real run refuses here too)\n'
      fi
      printf '\n'
    } >&2
    exit 1
  fi
  if [ "$UPSTREAM" = "127.0.0.1" ] && [ -z "$UPSTREAM_ARG" ]; then
    note "the rendered vhost proxies to 127.0.0.1:${PORT}; if the proxy is in another container,"
    note "re-render with the org host address:  --upstream <org-host-ip>"
  fi
fi

# =========================================================================== signing key
say "organizer signing key"
SEED=""
if [ "$ROTATE_KEY" = 1 ]; then
  if [ -f "$ENV_FILE" ] && [ "$MODE" != dry-run ]; then
    cp -p "$ENV_FILE" "${ENV_FILE}.bak.$(date -u +%Y%m%dT%H%M%SZ)"
    ok "previous env file backed up next to it"
  fi
  warn "--rotate-key: every phone must import the new public key before it can verify desk frames"
  SEED="$(openssl rand -hex 32)"
elif [ -n "$SEED_HEX_ARG" ]; then
  SEED="$SEED_HEX_ARG"
  warn "--seed-hex puts a secret into your shell history; prefer --seed-file"
elif [ -n "$SEED_FILE" ]; then
  [ -r "$SEED_FILE" ] || die "--seed-file ${SEED_FILE} is not readable"
  SEED="$(tr -d ' \t\r\n' < "$SEED_FILE")"
elif hex64 "${EXISTING_SEED:-}"; then
  SEED="$EXISTING_SEED"
else
  SEED="$(openssl rand -hex 32)"
  note "generated a fresh Ed25519 seed (no seed source given)"
fi
hex64 "$SEED" || die "the signing seed must be exactly 64 lowercase hex characters (Ed25519 seed, contract §7)"
if [ -n "${EXISTING_SEED:-}" ] && [ "$SEED" != "$EXISTING_SEED" ] && [ "$ROTATE_KEY" != 1 ]; then
  warn "the given seed differs from ${ENV_FILE}: the env file wins (use --rotate-key to change the key)"
  SEED="$EXISTING_SEED"
fi

# pk + src_id, derived with the seed in the environment only (contract §7: src_id = SHA-256(pk)[0..8]).
KEYINFO="$(ORG_SEED_TMP="$SEED" "$NODE_BIN" -e '
const c = require("node:crypto");
const seed = Buffer.from(process.env.ORG_SEED_TMP, "hex");
if (seed.length !== 32) { console.error("bad seed length"); process.exit(1); }
const der = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]);
const pk = c.createPublicKey(c.createPrivateKey({ key: der, format: "der", type: "pkcs8" }))
  .export({ format: "der", type: "spki" }).subarray(-32);
const src = c.createHash("sha256").update(pk).digest().subarray(0, 8);
process.stdout.write(pk.toString("hex") + " " + src.toString("hex"));
')" || die "could not derive the public key from the seed"
ORG_PK="${KEYINFO%% *}"
ORG_SRC_ID="${KEYINFO##* }"
hex64 "$ORG_PK" || die "derived public key is not 32 bytes of hex"
ok "key_id ${KEY_ID}: pk ${ORG_PK}"
note "src_id ${ORG_SRC_ID}  (what phones see as the frame source)"

# =========================================================================== desk credential
# The desk password is NOT an environment variable. RUNBOOK §D5 rules that the scrypt hash
# belongs in an org_users row with the server's own pinned constants (N=16384 r=8 p=1,
# keylen 32, 16-byte CSPRNG salt as 32 lowercase hex, 64 hex output). The installer therefore
# provisions the user through the service's own route — POST /org/v1/users with the
# ORG_DESK_TOKEN bootstrap bearer — so the hash can never drift from the pin, and org.env
# carries only the bootstrap bearer. An ORG_DESK_SECRET_SCRYPT line the service never reads is
# exactly the trap this replaces: the operator would believe they configured something.
DESK_SECRET=""
DESK_SECRET_SOURCE=""
if [ -n "$DESK_SECRET_FILE" ]; then
  [ -r "$DESK_SECRET_FILE" ] || die "--desk-secret-file ${DESK_SECRET_FILE} is not readable"
  DESK_SECRET="$(tr -d '\r\n' < "$DESK_SECRET_FILE")"
  if [ "${#DESK_SECRET}" -lt 12 ]; then
    die "the desk secret must be at least 12 characters (the service enforces the same minimum, RUNBOOK §D5)"
  fi
  DESK_SECRET_SOURCE="--desk-secret-file"
elif [ "$ROTATE_DESK_SECRET" = 1 ]; then
  DESK_SECRET="$("$NODE_BIN" -e 'process.stdout.write(require("node:crypto").randomBytes(18).toString("hex"))')"
  DESK_SECRET_SOURCE="--rotate-desk-secret"
elif [ ! -f "$ENV_FILE" ]; then
  DESK_SECRET="$("$NODE_BIN" -e 'process.stdout.write(require("node:crypto").randomBytes(18).toString("hex"))')"
  DESK_SECRET_SOURCE="generated"
else
  DESK_SECRET_SOURCE=""
  note "no desk secret supplied: the existing desk user is kept (pass --desk-secret-file to set one, --rotate-desk-secret to issue a new password)"
fi
if [ -n "$DESK_SECRET_SOURCE" ]; then
  ok "desk credential source: ${DESK_SECRET_SOURCE} (user ${DESK_USER}, ${#DESK_SECRET} chars)"
fi
# A stale inert key from an earlier kit run is reported, not silently rewritten: org.env is only
# written when the operator asks for it.
if [ -f "$ENV_FILE" ] && grep -qE '^ORG_DESK_SECRET_SCRYPT=' "$ENV_FILE"; then
  warn "${ENV_FILE} still carries ORG_DESK_SECRET_SCRYPT from an earlier kit run — the service never reads it (RUNBOOK §D5). It is dropped the next time the file is rewritten (--rotate-desk-secret / --rotate-key)."
fi

# =========================================================================== layout
say "install tree (${PREFIX})"
if [ -d "$REL_DIR" ] && [ -f "${REL_DIR}/RELEASE" ]; then
  ok "release ${RELEASE_ID} is already on disk: left untouched (use --release-id <id>-2 for a new one)"
else
  do_dir 755 "$PREFIX"
  do_dir 755 "$REL_DIR"
  if [ "$MODE" = dry-run ]; then
    ok "would create the release payload below"
  fi
fi

say "state directory (${STATE_DIR})"
if [ -d "$STATE_DIR" ]; then
  ok "exists — left exactly as it is (owner $(stat -c '%U:%G' "$STATE_DIR"), mode $(stat -c '%a' "$STATE_DIR"))"
  note "state is never touched by an install or a rollback: org.db and its WAL survive both"
else
  do_dir 750 "$STATE_DIR"
  ok "created once (owner ${SERVICE_USER}:${SERVICE_GROUP}, mode 0750); org.db appears on first start"
fi

say "log directory (${LOG_DIR})"
if [ -d "$LOG_DIR" ]; then
  ok "exists — left as it is"
else
  do_dir 750 "$LOG_DIR"
  ok "created (only used when the service runs as a plain process, not under systemd)"
fi

# =========================================================================== payload
say "release payload (${REL_DIR})"
if [ -f "${REL_DIR}/RELEASE" ] && [ "$MODE" != dry-run ]; then
  ok "already installed; nothing copied"
else
  for p in $PAYLOAD ${WITH_PATHS[@]+"${WITH_PATHS[@]}"}; do
    if [ "$MODE" = dry-run ]; then
      printf '   would: copy %s -> %s/%s\n' "${SRC}/${p}" "$REL_DIR" "$p"
      continue
    fi
    mkdir -p "$(dirname -- "${REL_DIR}/${p}")"
    cp -a "${SRC}/${p}" "$(dirname -- "${REL_DIR}/${p}")/"
    CHANGED=$((CHANGED + 1))
    ok "copied ${p}"
  done

  # The desk the operator sees: organizer-web/ staged flat at site/ (index.html loads
  # styles.css / app.js relatively) and under site/organizer-web/ (mirrors deploy/uplink).
  if [ "$MODE" != dry-run ]; then
    mkdir -p "${REL_DIR}/site/organizer-web"
    for asset in index.html styles.css app.js domain.js api.js poll.js mock-service.js README.md; do
      if [ -f "${SRC}/organizer-web/${asset}" ]; then
        install -m 644 "${SRC}/organizer-web/${asset}" "${REL_DIR}/site/${asset}"
        install -m 644 "${SRC}/organizer-web/${asset}" "${REL_DIR}/site/organizer-web/${asset}"
      fi
    done
    if [ -d "${SRC}/fixtures/map" ]; then
      mkdir -p "${REL_DIR}/site/fixtures/map"
      cp -a "${SRC}/fixtures/map/." "${REL_DIR}/site/fixtures/map/" 2>/dev/null || true
    fi
    if [ ! -f "${SRC}/organizer-web/index.html" ]; then
      warn "organizer-web/index.html is missing: the desk will not load and verify.sh fails desk-html"
    fi
    ok "desk staged at ${REL_DIR}/site (flat + organizer-web/)"

    # The kit that produced this release travels with it: audit trail, not a dependency.
    mkdir -p "${REL_DIR}/kit/nginx" "${REL_DIR}/kit/nftables" "${REL_DIR}/docs"
    for f in install.sh verify.sh rollback.sh lib.sh selftest.sh firewall-test.sh \
             org.env.example linkup-org.service.in nginx/linkup-org.locations.conf \
             nftables/linkup-org.nft; do
      if [ -f "${KIT_DIR}/${f}" ]; then install -m 644 "${KIT_DIR}/${f}" "${REL_DIR}/kit/${f}"; fi
    done
    for f in install.sh verify.sh rollback.sh firewall-test.sh; do
      if [ -f "${REL_DIR}/kit/${f}" ]; then chmod 755 "${REL_DIR}/kit/${f}"; fi
    done
    if [ -f "${SRC}/docs/ops/ORG-DEPLOY.md" ]; then
      install -m 644 "${SRC}/docs/ops/ORG-DEPLOY.md" "${REL_DIR}/docs/ORG-DEPLOY.md"
    fi
    if [ -f "${SRC}/docs/ops/ORGANIZER-PLATFORM.md" ]; then
      install -m 644 "${SRC}/docs/ops/ORGANIZER-PLATFORM.md" "${REL_DIR}/docs/ORGANIZER-PLATFORM.md"
    fi

    SOURCE_SHA="$(git -C "$SRC" rev-parse HEAD 2>/dev/null || echo unknown)"
    SOURCE_REF="$(git -C "$SRC" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
    cat > "${REL_DIR}/RELEASE" <<EOF
release=${RELEASE_ID}
source_sha=${SOURCE_SHA}
source_ref=${SOURCE_REF}
created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
service_entry=${SERVICE_ENTRY}
node=$("$NODE_BIN" -v)
port=${PORT}
bind=${HOST}
vhost_upstream=${UPSTREAM_HOST}
site_root=${SITE_ROOT}
state_dir=${STATE_DIR}
state_owner=${SERVICE_USER}:${SERVICE_GROUP}
env_file=${ENV_FILE}
key_id=${KEY_ID}
org_pk=${ORG_PK}
org_src_id=${ORG_SRC_ID}
EOF
    chmod 644 "${REL_DIR}/RELEASE"
    ok "kit + contract docs copied into the release; RELEASE records source sha ${SOURCE_SHA:0:12}"
  fi
fi

# =========================================================================== current symlink
say "current symlink (${CURRENT_LINK})"
PREVIOUS=""
if [ -e "$CURRENT_LINK" ]; then PREVIOUS="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"; fi
if [ "$MODE" = dry-run ]; then
  printf '   would: point current -> %s (was %s)\n' "$REL_DIR" "${PREVIOUS:-nothing}"
elif [ "$PREVIOUS" = "$REL_DIR" ]; then
  ok "already points at ${RELEASE_ID} (unchanged)"
else
  ln -sfn "$REL_DIR" "${CURRENT_LINK}.tmp.$$"
  mv -Tf "${CURRENT_LINK}.tmp.$$" "$CURRENT_LINK"
  printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$RELEASE_ID" \
    "$(if [ -n "$PREVIOUS" ]; then basename "$PREVIOUS"; else echo none; fi)" >> "$HISTORY_FILE"
  CHANGED=$((CHANGED + 1))
  ok "switched: ${PREVIOUS:-nothing} -> ${REL_DIR}"
  if [ -n "$PREVIOUS" ]; then
    note "rollback to it: sudo deploy/org/rollback.sh (returns to $(basename "$PREVIOUS"))"
  fi
fi

# =========================================================================== env file
say "environment file (${ENV_FILE})"
REWRITE_ENV=0
if [ ! -f "$ENV_FILE" ]; then
  REWRITE_ENV=1
elif [ "$ROTATE_KEY" = 1 ]; then
  REWRITE_ENV=1
elif [ -n "$EXISTING_PORT" ] && [ "$PORT" != "$EXISTING_PORT" ]; then
  REWRITE_ENV=1
  note "--port ${PORT} differs from the configured ${EXISTING_PORT}: rewriting (org.db is untouched)"
elif [ "$BIND_ARG_GIVEN" = 1 ] && [ "$HOST" != "${EXISTING_HOST:-$DEFAULT_HOST}" ]; then
  REWRITE_ENV=1
  note "--bind ${HOST} differs from the configured ${EXISTING_HOST:-$DEFAULT_HOST}: rewriting (org.db is untouched)"
fi

if [ "$MODE" = dry-run ]; then
  if [ "$REWRITE_ENV" = 1 ]; then
    printf '   would: write %s (0600, seed %s…, key_id %s, desk user %s)\n' "$ENV_FILE" "${SEED:0:8}" "$KEY_ID" "$DESK_USER"
  else
    printf '   would: keep %s and enforce mode 0600\n' "$ENV_FILE"
  fi
elif [ "$REWRITE_ENV" = 1 ]; then
  do_env_dir 750 "$ETC_DIR"
  TMP_ENV="$(umask 077; mktemp)"
  # Keep an existing bootstrap bearer: rewriting the file (--rotate-key, --port, --bind) used to
  # mint a new one, and a new token only becomes valid after the service restarts, which made a
  # bind change look like a broken desk.
  DESK_TOKEN="$(env_value ORG_DESK_TOKEN || true)"
  if ! printf '%s' "$DESK_TOKEN" | grep -qE '^[0-9a-f]{32,}$'; then
    DESK_TOKEN="$("$NODE_BIN" -e 'process.stdout.write(require("node:crypto").randomBytes(32).toString("hex"))')"
  fi
  HEAT_TOKEN="$(env_value ORG_HEAT_TOKEN || true)"
  {
    printf '# %s — written by deploy/org/install.sh at %s\n' "$ENV_FILE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# 0600. Secret values are single-quoted: systemd EnvironmentFile does no expansion,\n'
    printf '# and quoting keeps the file safe if a human ever sources it in a shell.\n'
    printf '# Secrets stay out of the repository and out of every command line: systemd\n'
    printf '# hands this file to the process through EnvironmentFile= and nothing else.\n\n'
    printf '# bind address: 127.0.0.1 = loopback only (contract §4 default), 0.0.0.0 or this\n'
    printf "# host's own address = reachable from the proxy container (then apply the shipped\n"
    printf '# nftables guard, deploy/org/nftables/linkup-org.nft, and run firewall-test.sh).\n'
    printf 'ORG_HOST=%s\n' "$HOST"
    printf 'ORG_PORT=%s\n' "$PORT"
    printf 'ORG_DB_PATH=%s/org.db\n' "$STATE_DIR"
    printf '# the desk root the vhost serves for / (also what the self-test fixture reads)\n'
    printf 'ORG_SITE_DIR=%s\n' "$SITE_ROOT"
    printf '\n# organizer signing key — contract §3/§7 (Ed25519 seed, key_id 1..8)\n'
    printf 'ORG_SIGNING_KEY_ID=%s\n' "$KEY_ID"
    printf "ORG_SIGNING_SEED_HEX='%s'\n" "$SEED"
    printf '\n# desk access — contract §3: the password itself is NEVER here. The scrypt hash lives in\n'
    printf '# an org_users row and is minted by the service (POST /org/v1/users) with its pinned\n'
    printf '# constants, because RUNBOOK §D5 rules that no environment variable carries it.\n'
    printf 'ORG_DESK_USER=%s\n' "$DESK_USER"
    printf 'ORG_DESK_ROLE=%s\n' "$DESK_USER"
    printf "# bootstrap lead bearer: the one-shot credential install.sh uses to provision the desk\n"
    printf "# user. It is a bearer, never a password, and POST /org/v1/session will not accept it.\n"
    printf "ORG_DESK_TOKEN='%s'\n" "$DESK_TOKEN"
    printf '\n# heat — contract §6 desk route #7, §3 "Service -> heat"\n'
    printf 'ORG_HEAT_URL=http://127.0.0.1:8787\n'
    printf "ORG_HEAT_TOKEN='%s'\n" "$HEAT_TOKEN"
  } > "$TMP_ENV"
  do_env_file 600 "$TMP_ENV" "$ENV_FILE"
  rm -f "$TMP_ENV"
  ok "written: mode 0600 (owner root on a real install)"
else
  chmod 600 "$ENV_FILE"
  if [ "$(id -u)" -eq 0 ]; then chown root:root "$ENV_FILE"; fi
  ok "kept as it is (never regenerated); mode 0600 enforced"
fi

# =========================================================================== systemd unit
say "systemd unit (${UNIT_FILE})"
RENDERED_UNIT="$(umask 077; mktemp)"
sed -e "s#__PREFIX__#${PREFIX}#g" \
    -e "s#__ENV_FILE__#${ENV_FILE}#g" \
    -e "s#__STATE_DIR__#${STATE_DIR}#g" \
    -e "s#__SERVICE_USER__#${SERVICE_USER}#g" \
    -e "s#__SERVICE_GROUP__#${SERVICE_GROUP}#g" \
    -e "s#__NODE_BIN__#${NODE_BIN:-/usr/bin/node}#g" \
    -e "s#__SERVICE_ENTRY__#${SERVICE_ENTRY}#g" \
    "${KIT_DIR}/linkup-org.service.in" > "$RENDERED_UNIT"
if [ "$MODE" = dry-run ]; then
  printf '   would: install %s (User=%s, EnvironmentFile=%s, no secret in ExecStart)\n' "$UNIT_FILE" "$SERVICE_USER" "$ENV_FILE"
else
  do_env_dir 755 "$UNIT_DIR"
  if [ -f "$UNIT_FILE" ] && diff -q "$RENDERED_UNIT" "$UNIT_FILE" >/dev/null 2>&1; then
    ok "unchanged"
  else
    do_env_file 644 "$RENDERED_UNIT" "$UNIT_FILE"
    ok "installed (User=${SERVICE_USER}, EnvironmentFile=${ENV_FILE}, ReadWritePaths=${STATE_DIR})"
  fi
fi
rm -f "$RENDERED_UNIT"

# =========================================================================== nginx snippet
say "nginx locations snippet (rendered for this deployment)"
RENDERED_CONF="${REL_DIR}/kit/nginx/linkup-org.locations.rendered.conf"
if [ "$MODE" = dry-run ]; then
  printf '   would: render %s with __ORG_UPSTREAM__=%s, __ORG_PORT__=%s and __SITE_ROOT__=%s\n' \
    "$RENDERED_CONF" "$UPSTREAM_HOST" "$PORT" "$SITE_ROOT"
elif [ -d "$REL_DIR" ]; then
  sed -e "s#__ORG_UPSTREAM__#${UPSTREAM_HOST}#g" -e "s#__ORG_PORT__#${PORT}#g" \
      -e "s#__SITE_ROOT__#${SITE_ROOT}#g" \
      "${KIT_DIR}/nginx/linkup-org.locations.conf" > "$RENDERED_CONF"
  chmod 644 "$RENDERED_CONF"
  ok "rendered: (release)/kit/nginx/linkup-org.locations.rendered.conf"
  note "this kit does not edit a live vhost; the four-step enable is docs/ops/ORG-DEPLOY.md §6"
fi

# =========================================================================== service
say "service (systemd=${DO_SYSTEMD})"
if [ "$MODE" = dry-run ]; then
  if [ "$DO_SYSTEMD" = yes ]; then
    printf '   would: systemctl daemon-reload && systemctl enable --now linkup-org.service\n'
    if [ -n "$DESK_SECRET_SOURCE" ]; then
      printf '   would: POST /org/v1/users with the bootstrap bearer to provision desk user %s\n' "$DESK_USER"
    fi
  else
    printf '   would: not start anything (no systemd in this mode)\n'
  fi
elif [ "$DO_SYSTEMD" = yes ] && command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload
  systemctl enable linkup-org.service >/dev/null 2>&1 || warn "systemctl enable failed"
  systemctl restart linkup-org.service || warn "systemctl restart failed: journalctl -u linkup-org -n 50 --no-pager"
  CHANGED=$((CHANGED + 1))
  sleep 1
  if systemctl is-active --quiet linkup-org.service; then
    ok "linkup-org.service is active"
    say "desk user (POST /org/v1/users — the service mints the scrypt hash, §9 row 25)"
    if [ -n "$DESK_SECRET_SOURCE" ]; then
      DESK_TOKEN_NOW="$(env_value ORG_DESK_TOKEN || true)"
      # probe loopback on purpose: 0.0.0.0 is a bind, not a connect address
      if provision_desk "$DESK_SECRET" "http://127.0.0.1:${PORT}" "$DESK_TOKEN_NOW"; then
        CHANGED=$((CHANGED + 1))
      else
        warn "the service is up but the desk user was not provisioned: sudo deploy/org/install.sh --provision-desk --desk-secret-file <file>"
      fi
    else
      note "no desk secret in this run: the existing desk user is untouched (POST /org/v1/users was not called)"
    fi
  else
    warn "linkup-org.service is NOT active: journalctl -u linkup-org -n 50 --no-pager"
    warn "the desk user was NOT provisioned (it needs a running service): install.sh --provision-desk --desk-secret-file <file> once the unit is up"
  fi
else
  note "not started here (this mode has no systemd): before the desk can log in, run"
  note "  deploy/org/install.sh --provision-desk --desk-secret-file <file>   once the service is listening"
fi

# =========================================================================== summary
say "summary"
if [ "$MODE" = dry-run ]; then
  printf '   dry-run: nothing was written. Re-run without --dry-run (as root on the host) to apply.\n'
else
  printf '   changes this run: %s\n' "$CHANGED"
fi
cat <<EOF
   release  : ${REL_DIR}
   current  : ${CURRENT_LINK} -> ${RELEASE_ID}
   state    : ${STATE_DIR} (kept across reinstalls; holds org.db — back it up, never delete it)
   env      : ${ENV_FILE} (0600)
   unit     : ${UNIT_FILE}
   signer   : key_id ${KEY_ID}  pk ${ORG_PK}
              src_id ${ORG_SRC_ID}  -> this key goes into org_keys.json (SPEC §7.2)
   listen   : ${HOST}:${PORT} $(if [ "$HOST_IS_LOOPBACK" = 1 ]; then printf '(loopback only; nginx terminates TLS)'; else printf '(reachable from the proxy container — apply deploy/org/nftables/linkup-org.nft)'; fi)
   upstream : http://${UPSTREAM_HOST}:${PORT} (what the rendered nginx snippet proxies to)
   verify   : sudo deploy/org/verify.sh
   rollback : sudo deploy/org/rollback.sh      (one command, previous release)
   docs     : docs/ops/ORG-DEPLOY.md
EOF
if [ -n "$DESK_SECRET" ]; then
  cat <<EOF

   ==> DESK PASSWORD (shown once — put it in your password manager now)
       user     : ${DESK_USER}
       password : ${DESK_SECRET}

   It was minted by the service as an scrypt row in org.db (POST /org/v1/users, constants from
   the service: N=16384 r=8 p=1, 16-byte salt — RUNBOOK §D5). It is NOT in ${ENV_FILE}: that
   file holds only the ORG_DESK_TOKEN bootstrap bearer, which is not a password and cannot sign
   in. Lost it?   sudo deploy/org/install.sh --rotate-desk-secret
EOF
fi
exit 0
