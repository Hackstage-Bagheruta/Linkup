#!/usr/bin/env bash
# deploy/org/selftest/clean-host-install.sh — the G1 proof, runnable by hand.
#
# The first real deploy died with `install: invalid user 'linkup-org'` because install.sh never
# created its service account, and deploy/org/selftest.sh could not see it: the self-test installs
# into a throwaway root as the current user, and that path never touches install(1)'s -o/-g.
#
# This script reproduces the fresh-container case instead: it runs the REAL installer as uid 0
# against a clean /etc (no linkup-org user, no linkup-org group) with /opt, /var/lib and /var/log
# replaced by empty tmpfs, inside its own mount namespace. It then asserts the account is created,
# the state dir belongs to it, a second run is idempotent, and no `invalid user` appears anywhere.
#
# Nothing outside this script's namespace is touched: the /etc it edits is a copy.
#
# Usage:
#   deploy/org/selftest/clean-host-install.sh [SOURCE_DIR] [PORT]
#       On a normal host it re-executes itself under `unshare` with the subordinate id ranges
#       useradd needs, so no root and no setup are required. On a fresh container (already root)
#       it re-executes under a plain `unshare -m`.
#   deploy/org/selftest/clean-host-install.sh --inside SOURCE_DIR PORT
#       Already root inside a mount namespace: do the work, do not re-execute (selftest.sh
#       scenario 11 drives it this way when it wants to own the namespace).
#
# Exit: 0 every result line was ok, 1 at least one was bad, 2 bad usage,
#       77 cannot run here (no user namespaces / no subordinate ranges) — never a silent pass.
#
# Called by deploy/org/selftest.sh scenario 11. Background: docs/ops/ORG-DEPLOY.md §2.1, §9.
set -uo pipefail

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SELF="${KIT_DIR}/selftest/${BASH_SOURCE[0]##*/}"

say() { printf '%s\n' "$*"; }
r()   { printf 'RESULT %s %s\n' "$1" "$2"; [ "$1" = bad ] && BADS=$((BADS + 1)); return 0; }

# --------------------------------------------------------------------------- the work
do_work() { # $1 source tree, $2 port
  local SRC="$1" PORT_ARG="$2" SCRATCH
  BADS=0
  # A throwaway root is exported by the self-test of the kit itself; that is exactly what must NOT
  # apply here — the point is the real paths, with the account actually created.
  unset LINKUP_ORG_ROOT LINKUP_ORG_PREFIX LINKUP_ORG_STATE_DIR LINKUP_ORG_ETC_DIR \
        LINKUP_ORG_ENV LINKUP_ORG_UNIT_DIR LINKUP_ORG_UNIT LINKUP_ORG_LOG_DIR

  SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/linkup-org-clean-host.XXXXXX")" || { say "cannot create a scratch dir"; exit 90; }
  trap 'rm -rf "$SCRATCH"' EXIT
  mkdir -p "$SCRATCH/etc/systemd/system"
  local f
  for f in passwd group shadow gshadow nsswitch.conf hosts resolv.conf localtime login.defs; do
    [ -r "/etc/$f" ] && cp -L "/etc/$f" "$SCRATCH/etc/$f"
  done
  # The test host may well carry the account (CT120 does). Strip it from the COPIES, so the
  # namespace really is a host that has never seen linkup-org — otherwise this scenario would
  # either prove nothing or fail a host that is working fine.
  for f in passwd group shadow gshadow; do
    [ -f "$SCRATCH/etc/$f" ] || continue
    grep -v '^linkup-org:' "$SCRATCH/etc/$f" > "$SCRATCH/etc/$f.new" || true
    mv -f "$SCRATCH/etc/$f.new" "$SCRATCH/etc/$f"
  done

  mount --bind "$SCRATCH/etc" /etc || { say "cannot bind a clean /etc"; exit 90; }
  mount -t tmpfs tmpfs /opt     || { say "cannot mount a scratch /opt"; exit 90; }
  mount -t tmpfs tmpfs /var/lib || { say "cannot mount a scratch /var/lib"; exit 90; }
  mount -t tmpfs tmpfs /var/log || { say "cannot mount a scratch /var/log"; exit 90; }

  [ "$(id -u)" = 0 ] || { say "not root inside the namespace (uid $(id -u))"; exit 90; }
  if getent passwd linkup-org >/dev/null 2>&1 || getent group linkup-org >/dev/null 2>&1; then
    r bad "the clean host already carries linkup-org — this scenario proves nothing"
  else
    r ok "the clean host has no linkup-org user and no linkup-org group"
  fi

  local run_out="$SCRATCH/run1.out" rc1 uid1 owner
  "${SRC}/deploy/org/install.sh" --source "$SRC" --no-systemd --payload organizer-web \
    --with deploy/org/selftest --service-entry deploy/org/selftest/contract-fixture-server.mjs \
    --port "$PORT_ARG" --release-id clean-1 \
    --seed-hex 00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff > "$run_out" 2>&1
  rc1=$?
  sed 's/^/INSTALL1 /' "$run_out"
  [ "$rc1" = 0 ] && r ok "install.sh finished on a host that had no service account (exit 0)" \
    || r bad "install.sh exited ${rc1} on a clean host (the G1 failure shape)"
  getent passwd linkup-org >/dev/null 2>&1 \
    && r ok "it created the service user: $(getent passwd linkup-org | cut -d: -f1,3,4,7)" \
    || r bad "the service user was not created"
  getent group linkup-org >/dev/null 2>&1 && r ok "it created the service group linkup-org" \
    || r bad "the service group was not created"
  owner="$(stat -c '%U:%G' /var/lib/linkup-org 2>/dev/null)"
  [ "$owner" = "linkup-org:linkup-org" ] \
    && r ok "the state dir is owned by linkup-org:linkup-org (mode $(stat -c '%a' /var/lib/linkup-org))" \
    || r bad "the state dir owner is ${owner:-missing}, expected linkup-org:linkup-org"
  uid1="$(id -u linkup-org 2>/dev/null || true)"

  "${SRC}/deploy/org/install.sh" --source "$SRC" --no-systemd --payload organizer-web \
    --with deploy/org/selftest --service-entry deploy/org/selftest/contract-fixture-server.mjs \
    --port "$PORT_ARG" --release-id clean-2 \
    --seed-hex 00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff > "$SCRATCH/run2.out" 2>&1
  local rc2=$?
  sed 's/^/INSTALL2 /' "$SCRATCH/run2.out"
  [ "$rc2" = 0 ] && r ok "a second install.sh run exits 0 (idempotent)" \
    || r bad "the second install.sh run exited ${rc2}"
  grep -q 'exists (uid ' "$SCRATCH/run2.out" \
    && r ok "the second run reports the account as existing and leaves it as it is" \
    || r bad "the second run did not recognise the existing account"
  [ "$(id -u linkup-org 2>/dev/null)" = "$uid1" ] \
    && r ok "the account was not re-created with a different uid (${uid1:-none})" \
    || r bad "the account uid changed on the second run"
  grep -q 'invalid user' "$run_out" "$SCRATCH/run2.out" 2>/dev/null \
    && r bad "an 'invalid user' error is still in the installer output" \
    || r ok "no 'invalid user' in either run"
  exit $([ "$BADS" -eq 0 ] && echo 0 || echo 1)
}

# --------------------------------------------------------------------------- argument handling
MODE=run
if [ "${1:-}" = "--inside" ]; then MODE=inside; shift; fi
SRC="${1:-$(cd -- "${KIT_DIR}/../.." && pwd)}"
PORT_ARG="${2:-18790}"
case "$PORT_ARG" in ''|*[!0-9]*) say "PORT must be numeric"; exit 2 ;; esac

if [ "$MODE" = inside ]; then
  do_work "$SRC" "$PORT_ARG"
fi

if [ "${LINKUP_CLEAN_HOST_IN_NS:-0}" = 1 ]; then
  do_work "$SRC" "$PORT_ARG"
fi

# --------------------------------------------------------------------------- re-exec inside ns
if ! command -v unshare >/dev/null 2>&1; then
  say "SKIP-UNSUPPORTED: unshare is not installed (util-linux). Run this on a fresh container, or"
  say "                 with --inside from any host that can give you root in a mount namespace."
  exit 77
fi
MAPS=()
if [ "$(id -u)" -ne 0 ]; then
  SUBUID="$(awk -F: -v u="$(id -un)" '$1 == u { print $2":"$3; exit }' /etc/subuid 2>/dev/null)"
  SUBGID="$(awk -F: -v g="$(id -gn)" '$1 == g { print $2":"$3; exit }' /etc/subgid 2>/dev/null)"
  if [ -z "$SUBUID" ] || [ -z "$SUBGID" ]; then
    say "SKIP-UNSUPPORTED: no subordinate id range for $(id -un)/$(id -gn) in /etc/subuid or"
    say "                 /etc/subgid, and useradd inside a user namespace needs one to chown the"
    say "                 uid it picks. Create one, or run this as root on a fresh container."
    exit 77
  fi
  MAPS+=(--map-users=0:"$(id -u)":1 --map-users=1:"$SUBUID" --map-groups=0:"$(id -g)":1 --map-groups=1:"$SUBGID")
fi
if ! unshare "${MAPS[@]}" -m true 2>/dev/null; then
  say "SKIP-UNSUPPORTED: this kernel or container policy denies the private mount namespace"
  say "                 (unshare -m) this check needs. Run it on the host or a fresh container."
  exit 77
fi
LINKUP_CLEAN_HOST_IN_NS=1 exec unshare "${MAPS[@]}" -m bash "$SELF" "$SRC" "$PORT_ARG"
