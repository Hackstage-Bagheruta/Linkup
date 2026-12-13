#!/usr/bin/env bash
# LinkUp organizer backend rollback — one command back to the previous release.
#
# It flips ${PREFIX}/current to the release you came from, restarts the service and reports
# what survived. Nothing else changes:
#   * the state directory is NEVER touched (org.db + its WAL survive a rollback, and a
#     downgrade that cannot read the schema must be handled by the operator, not by this script)
#   * org.env keeps the signing key it already had: a rollback does not re-key phones
#   * the release you rolled away from stays on disk, so rolling forward is the same command
#
# Usage:
#   sudo deploy/org/rollback.sh                 # current -> the release it replaced
#   sudo deploy/org/rollback.sh --list          # what is on disk, and what current points at
#   sudo deploy/org/rollback.sh --dry-run       # print the plan, change nothing
#   sudo deploy/org/rollback.sh --to 172559efbf1f   # a specific release id
#   sudo deploy/org/rollback.sh --no-restart    # flip the symlink only (no systemctl)
#   sudo deploy/org/rollback.sh --verify        # run verify.sh afterwards (recommended)
#
# Exit: 0 rolled back (or already there), 1 refused/failed, 2 bad usage.
set -uo pipefail

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/org/lib.sh
. "${KIT_DIR}/lib.sh"

MODE=rollback
TARGET=""
DO_LIST=0
DO_RESTART=1
DO_VERIFY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE=dry-run ;;
    --list) DO_LIST=1 ;;
    --to) TARGET="${2:?--to needs a release id}"; shift ;;
    --no-restart) DO_RESTART=0 ;;
    --verify) DO_VERIFY=1 ;;
    -h|--help) sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'unknown argument: %s (try --help)\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

# Every release is a directory under PREFIX carrying the RELEASE metadata install.sh wrote.
release_dirs() {
  local d
  [ -d "$PREFIX" ] || return 0
  for d in "$PREFIX"/*/; do
    base="${d%/}"
    # `current` is the symlink itself: it must never be counted as a release, or a rollback
    # would happily point current at current.
    if [ -L "$base" ]; then continue; fi
    case "$(basename "$base")" in current|.*) continue ;; esac
    [ -f "${base}/RELEASE" ] || continue
    printf '%s\n' "$base"
  done | sort
}
release_id() { sed -n 's/^release=//p' "$1/RELEASE" 2>/dev/null | tail -n1; }
release_entry() { sed -n 's/^service_entry=//p' "$1/RELEASE" 2>/dev/null | tail -n1; }
release_created() { sed -n 's/^created=//p' "$1/RELEASE" 2>/dev/null | tail -n1; }
release_sha() { sed -n 's/^source_sha=//p' "$1/RELEASE" 2>/dev/null | tail -n1; }

CURRENT_DIR="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"
CURRENT_ID=""
if [ -n "$CURRENT_DIR" ]; then CURRENT_ID="$(release_id "$CURRENT_DIR")"; fi

if [ "$DO_LIST" = 1 ]; then
  say "releases under ${PREFIX}"
  if [ -z "$(release_dirs)" ]; then
    printf '   (none — nothing is installed at %s)\n' "$PREFIX"
    exit 1
  fi
  while IFS= read -r d; do
    id="$(release_id "$d")"
    marker="  "
    if [ "$d" = "$CURRENT_DIR" ]; then marker="->"; fi
    printf '   %s %-24s key_id=%s sha=%s built=%s\n' "$marker" "${id:-$(basename "$d")}" \
      "$(sed -n 's/^key_id=//p' "$d/RELEASE" | tail -n1)" \
      "$(release_sha "$d" | cut -c1-12)" "$(release_created "$d")"
  done < <(release_dirs)
  say "switch history (${HISTORY_FILE})"
  if [ -f "$HISTORY_FILE" ]; then tail -n 10 "$HISTORY_FILE" | sed 's/^/   /'; else printf '   (none yet)\n'; fi
  exit 0
fi

[ -d "$PREFIX" ] || die "nothing is installed at ${PREFIX} (run deploy/org/install.sh first)"
[ -n "$CURRENT_DIR" ] || die "${CURRENT_LINK} does not point anywhere: there is no installed release"
[ -n "$CURRENT_ID" ] || die "${CURRENT_DIR} has no RELEASE metadata: not a release this kit produced"

# --------------------------------------------------------------------------- pick the target
PREV_ID=""
PREV_DIR=""
if [ -z "$TARGET" ] && [ -f "$HISTORY_FILE" ]; then
  # The last line that switched TO the current release names what it replaced.
  PREV_ID="$(awk -v id="$CURRENT_ID" '$2 == id { p = $3 } END { if (p != "none") print p }' "$HISTORY_FILE" 2>/dev/null || true)"
fi
if [ -n "$TARGET" ]; then
  for d in $(release_dirs); do
    if [ "$(release_id "$d")" = "$TARGET" ]; then PREV_DIR="$d"; fi
  done
  [ -n "$PREV_DIR" ] || die "release '${TARGET}' is not under ${PREFIX} (try --list)"
else
  if [ -n "$PREV_ID" ] && [ -d "${PREFIX}/${PREV_ID}" ]; then
    PREV_DIR="${PREFIX}/${PREV_ID}"
  else
    # No usable history (first install, or the file was removed): newest release that is not current.
    PREV_DIR="$(release_dirs | grep -v -x -- "$CURRENT_DIR" | while read -r d; do
      printf '%s %s\n' "$(stat -c '%Y' "$d/RELEASE" 2>/dev/null || echo 0)" "$d"
    done | sort -rn | head -n1 | cut -d' ' -f2-)"
  fi
fi
[ -n "$PREV_DIR" ] || die "there is no previous release to roll back to (only $(basename "$CURRENT_DIR") is installed)"

PREV_ID="$(release_id "$PREV_DIR")"
PREV_ENTRY="$(release_entry "$PREV_DIR")"
[ -n "$PREV_ENTRY" ] || PREV_ENTRY="server/org/server.mjs"

# --------------------------------------------------------------------------- refuse to break things
if [ "$PREV_DIR" = "$CURRENT_DIR" ]; then
  ok "current already is ${PREV_ID} — nothing to roll back"
  exit 0
fi
[ -f "${PREV_DIR}/${PREV_ENTRY}" ] || die "${PREV_DIR}/${PREV_ENTRY} is missing: that release is incomplete, refusing to point current at it"
[ -f "${PREV_DIR}/site/index.html" ] || warn "${PREV_DIR}/site/index.html is missing: the desk will 404 after this rollback"

say "rollback plan"
printf '   from : %s  (%s)\n' "$CURRENT_ID" "$CURRENT_DIR"
printf '   to   : %s  (%s)\n' "$PREV_ID" "$PREV_DIR"
printf '   state: %s — untouched (org.db and its WAL are not versioned by a release)\n' "$STATE_DIR"
printf '   env  : %s — untouched (no re-keying on rollback)\n' "$ENV_FILE"
printf '   unit : %s — untouched (reads %s/current)\n' "$UNIT_FILE" "$PREFIX"

if [ "$MODE" = dry-run ]; then
  printf '\n   would: ln -sfn %s %s && restart linkup-org\n' "$PREV_DIR" "$CURRENT_LINK"
  printf '   dry-run: nothing was changed\n'
  exit 0
fi

if [ "$ROOT" = "/" ] && [ "$(id -u)" -ne 0 ]; then
  die "must run as root to restart the unit: sudo deploy/org/rollback.sh"
fi

# --------------------------------------------------------------------------- flip
say "switching"
ln -sfn "$PREV_DIR" "${CURRENT_LINK}.tmp.$$"
mv -Tf "${CURRENT_LINK}.tmp.$$" "$CURRENT_LINK"
printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$PREV_ID" "$CURRENT_ID" >> "$HISTORY_FILE"
ok "current -> ${PREV_ID}"

if [ "$DO_RESTART" = 1 ] && [ "$ROOT" = "/" ] && command -v systemctl >/dev/null 2>&1; then
  say "restarting"
  systemctl restart linkup-org.service || warn "systemctl restart failed: journalctl -u linkup-org -n 50 --no-pager"
  sleep 1
  if systemctl is-active --quiet linkup-org.service; then
    ok "linkup-org.service is active on ${PREV_ID}"
  else
    warn "linkup-org.service is not active — roll forward again if ${PREV_ID} cannot run"
  fi
else
  note "not restarted (--no-restart, or no systemd under ${ROOT})"
fi

if [ "$DO_VERIFY" = 1 ]; then
  say "verifying"
  VERIFY_ARGS=(--expect-entry "$PREV_ENTRY")
  if "${KIT_DIR}/verify.sh" "${VERIFY_ARGS[@]}"; then
    ok "the rolled-back release passes the acceptance gate"
  else
    warn "the rolled-back release fails the acceptance gate — see above, and roll forward if it is worse"
  fi
fi

say "done"
cat <<EOF
   current  : ${CURRENT_LINK} -> ${PREV_ID}
   survived : ${STATE_DIR} (data), ${ENV_FILE} (keys)
   forward  : sudo deploy/org/rollback.sh --to ${CURRENT_ID}
   list     : sudo deploy/org/rollback.sh --list
EOF
exit 0
