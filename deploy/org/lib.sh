#!/usr/bin/env bash
# deploy/org/lib.sh — shared helpers for install.sh, verify.sh and rollback.sh.
#
# Sourced, never executed. Dependencies: bash 4+, coreutils, curl. No jq, no node
# (node is probed by install.sh, not here) — the host has what a stock Debian LXC has.
#
# EVERY path is rooted at LINKUP_ORG_ROOT (default "/"). That is what lets the kit be
# exercised end to end against a throwaway install root, on a high port, with no root
# and no systemd (deploy/org/selftest.sh does exactly that).
#
# Layout produced by install.sh (mirrors the release-dir + current-symlink pattern the
# lead asked for):
#
#   ${PREFIX}/<release-id>/            immutable release payload  (default /opt/linkup-org/<sha>)
#   ${PREFIX}/current      -> <release-id>
#   ${PREFIX}/.releases.log            append-only switch history (rollback reads it)
#   ${STATE_DIR}                       /var/lib/linkup-org — created once, NEVER touched again
#   ${ETC_DIR}/org.env                 0600, secrets only, outside the repository
#   ${UNIT_FILE}                       systemd unit (rendered from linkup-org.service.in)

set -o pipefail

# --------------------------------------------------------------------------- output
say()  { printf '\n== %s\n' "$*"; }
ok()   { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
note() { printf '   ..   %s\n' "$*"; }
die()  { printf '   FAIL %s\n' "$*" >&2; exit 1; }

# --------------------------------------------------------------------------- paths
_org_root() {
  local r="${LINKUP_ORG_ROOT:-/}"
  if [ "$r" = "/" ] || [ -z "$r" ]; then printf '/'; else printf '%s' "${r%/}"; fi
}
join() { if [ "$1" = "/" ]; then printf '/%s' "${2#/}"; else printf '%s/%s' "${1%/}" "${2#/}"; fi; }

ROOT="$(_org_root)"
PREFIX="${LINKUP_ORG_PREFIX:-$(join "$ROOT" opt/linkup-org)}"
STATE_DIR="${LINKUP_ORG_STATE_DIR:-$(join "$ROOT" var/lib/linkup-org)}"
ETC_DIR="${LINKUP_ORG_ETC_DIR:-$(join "$ROOT" etc/linkup-org)}"
ENV_FILE="${LINKUP_ORG_ENV:-$(join "$ETC_DIR" org.env)}"
UNIT_DIR="${LINKUP_ORG_UNIT_DIR:-$(join "$ROOT" etc/systemd/system)}"
UNIT_FILE="${LINKUP_ORG_UNIT:-$(join "$UNIT_DIR" linkup-org.service)}"
LOG_DIR="${LINKUP_ORG_LOG_DIR:-$(join "$ROOT" var/log/linkup-org)}"
CURRENT_LINK="$PREFIX/current"
HISTORY_FILE="$PREFIX/.releases.log"

KIT_DIR="${KIT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}"

# Contract §4 / §9 row 22 and server/org's own defaults: loopback only, behind nginx.
DEFAULT_HOST="127.0.0.1"
DEFAULT_PORT="8788"

# --------------------------------------------------------------------------- env file
# Read one value out of org.env without sourcing it (sourcing would execute it).
env_value() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*$1=//p" "$ENV_FILE" | tail -n 1 \
    | sed -e 's/[[:space:]]*$//' -e "s/^[\"']//" -e "s/[\"']$//"
}
env_has() { [ -f "$ENV_FILE" ] && grep -qE "^[[:space:]]*$1=[^[:space:]]" "$ENV_FILE"; }

# Values that must never show up in a process command line or in a log line.
org_secrets() {
  local k v
  for k in ORG_SIGNING_SEED_HEX ORG_DESK_TOKEN ORG_HEAT_TOKEN ORG_DESK_SECRET ORG_DESK_SECRET_SCRYPT; do
    v="$(env_value "$k" || true)"
    case "$v" in ''|REPLACE_WITH*) continue ;; esac
    printf '%s\n' "$v"
  done
}

# --------------------------------------------------------------------------- http
# Created on first use, so install.sh (which never makes an HTTP call) leaves no temp dir.
HTTP_TMP=""
cleanup_http() { [ -n "$HTTP_TMP" ] && rm -rf "$HTTP_TMP"; return 0; }

# http_req METHOD URL [curl args...] -> sets HTTP_CODE, HTTP_BODY, HTTP_HEADERS
http_req() {
  local method="$1" url="$2"; shift 2
  if [ -z "$HTTP_TMP" ]; then HTTP_TMP="$(mktemp -d "${TMPDIR:-/tmp}/linkup-org-http.XXXXXX")"; fi
  HTTP_CODE="$(curl -sS -m "${HTTP_TIMEOUT:-5}" -X "$method" \
      -o "$HTTP_TMP/body" -D "$HTTP_TMP/head" -w '%{http_code}' \
      "$@" "$url" 2>"$HTTP_TMP/err" || true)"
  [ -n "${HTTP_CODE:-}" ] || HTTP_CODE=000
  HTTP_BODY="$(cat "$HTTP_TMP/body" 2>/dev/null || true)"
  HTTP_HEADERS="$(cat "$HTTP_TMP/head" 2>/dev/null || true)"
  HTTP_ERR="$(cat "$HTTP_TMP/err" 2>/dev/null || true)"
}

# First "error":"<code>" in the response body, or empty.
json_error() {
  printf '%s' "${1:-}" | sed -n 's/.*"error"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1
}
# First "error":"<code>" or "reason":"<reason>" (LOW-6 decode reasons arrive under either key).
json_reason() {
  local body="${1:-}"
  local e; e="$(json_error "$body")"
  [ -n "$e" ] && { printf '%s' "$e"; return; }
  printf '%s' "$body" | sed -n 's/.*"reason"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1
}
# Value of a flat JSON string/number/bool field.
json_field() {
  printf '%s' "${1:-}" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" | head -n1
}

# --------------------------------------------------------------------------- nft guard
# ONE definition of "is the guard for this port actually in front of it", shared by install.sh
# (which refuses to start a non-loopback service without it) and verify.sh's bind-guard gate.
# Two things used to disagree about it — install.sh only *advised* the guard, verify.sh *gated*
# it, and between them a split deploy could answer the world with nothing in front of the desk.
#
# Reading the kernel ruleset needs root + nft. A run that cannot inspect it has proven NOTHING,
# so both answer "no": the gate fails closed, which is the safe direction. The `nft` call is the
# authority on whether it could be read (as a plain user it exits non-zero with EPERM), which
# also keeps one shape for `sudo` on the host and for the self-test's throwaway root.
org_guard_table() { # -> the loaded inet linkup_org_guard text; exit 1 when it cannot be read
  command -v nft >/dev/null 2>&1 || return 1
  nft list table inet linkup_org_guard 2>/dev/null || return 1
}
org_guard_covers_port() { # port [table] -> 0 when the loaded table names that port and ends in reject/drop
  local port="$1" table
  if [ "$#" -ge 2 ]; then table="$2"; else table="$(org_guard_table)" || return 1; fi
  [ -n "$table" ] || return 1
  printf '%s' "$table" | grep -qE "dport ${port}[^0-9]" || return 1
  printf '%s' "$table" | grep -qE 'reject|drop' || return 1
  return 0
}

# --------------------------------------------------------------------------- misc
hex64() { printf '%s' "$1" | grep -qE '^[0-9a-f]{64}$'; }
port_free() { # port -> 0 when nothing listens
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    [ -z "$(ss -ltnH "sport = :$p" 2>/dev/null)" ]
  elif command -v lsof >/dev/null 2>&1; then
    ! lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1
  else
    ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null
  fi
}
