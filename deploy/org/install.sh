#!/usr/bin/env bash
# LinkUp organizer backend installer (server/org/server.mjs): /org/v1 desk + /device/v1 LOW-6 sync.
#
# Idempotent. Refuses without a root-only EnvironmentFile (the signing seed must never be the repo
# demo key). It does NOT touch the HEAT uplink service: deploy/uplink/install.sh owns that.
#
# Usage:
#   sudo deploy/org/install.sh              # install / update
#   sudo deploy/org/install.sh --dry-run    # print the plan, change nothing, no root needed
#        deploy/org/install.sh --preflight  # checks only
#        deploy/org/install.sh --stage-only # build /opt/linkup-org tree only (no root/systemd/nginx)
set -euo pipefail

SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
PREFIX="${LINKUP_ORG_PREFIX:-/opt/linkup-org}"
SERVICE_USER="${LINKUP_ORG_USER:-linkup-org}"
ENV_FILE="${LINKUP_ORG_ENV:-/etc/linkup-org/org.env}"
DATA_DIR="${LINKUP_ORG_DATA:-/var/lib/linkup-org}"
UNIT_SRC="${SRC_DIR}/deploy/org/linkup-org.service"
UNIT_DST="/etc/systemd/system/linkup-org.service"
LOC_SRC="${SRC_DIR}/deploy/org/linkup-uplink-org.locations.conf"
LOC_DST="/etc/nginx/linkup-org.locations.conf"
VHOST="/etc/nginx/sites-available/linkup-uplink.conf"
HEALTH_URL="http://127.0.0.1:8788/org/v1/health"

MODE=install
case "${1:-}" in
  --dry-run) MODE=dry-run ;;
  --preflight) MODE=preflight ;;
  --stage-only) MODE=stage-only ;;
  -h|--help) sed -n '2,14p' "${BASH_SOURCE[0]}"; exit 0 ;;
  "") ;;
  *) echo "unknown argument: $1 (use --dry-run, --preflight, --stage-only or --help)" >&2; exit 2 ;;
esac

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
die() { printf '   FAIL %s\n' "$*" >&2; exit 1; }
run() {
  if [ "$MODE" = dry-run ]; then printf '   would: %s\n' "$*"; return 0; fi
  "$@"
}

if [ "$MODE" = stage-only ] && [ "$(id -u)" -ne 0 ]; then
  INSTALL_OWN=()
else
  INSTALL_OWN=(-o root -g root)
fi

require_root() {
  case "$MODE" in dry-run|preflight|stage-only) return 0 ;; esac
  [ "$(id -u)" -eq 0 ] || die "must run as root: sudo deploy/org/install.sh"
}

env_value() { sed -n "s/^[[:space:]]*$1=//p" "$ENV_FILE" | tail -n 1 | sed 's/[[:space:]]*$//'; }
env_has() { grep -qE "^[[:space:]]*$1=[^[:space:]]" "$ENV_FILE"; }

# ---------------------------------------------------------------------------
say "environment file (${ENV_FILE})"
if [ ! -f "$ENV_FILE" ]; then
  cat >&2 <<EOF
   FAIL no environment file at ${ENV_FILE}

     install -d -o root -g root -m 750 /etc/linkup-org
     install -o root -g root -m 600 ${SRC_DIR}/deploy/org/org.env.example ${ENV_FILE}
     editor ${ENV_FILE}      # ORG_SIGNING_SEED_HEX + ORG_DESK_TOKEN
     sudo ${SRC_DIR}/deploy/org/install.sh
EOF
  exit 1
fi
ok "found ${ENV_FILE}"

env_has ORG_SIGNING_SEED_HEX || die "ORG_SIGNING_SEED_HEX is missing or empty in ${ENV_FILE}"
SEED="$(env_value ORG_SIGNING_SEED_HEX)"
case "$SEED" in REPLACE_WITH*|"") die "ORG_SIGNING_SEED_HEX still holds the example placeholder" ;; esac
printf '%s' "$SEED" | grep -qE '^[0-9a-f]{64}$' || die "ORG_SIGNING_SEED_HEX must be 64 lowercase hex characters"
ok "ORG_SIGNING_SEED_HEX is a 64-hex Ed25519 seed"

TOKEN="$(env_value ORG_DESK_TOKEN || true)"
if [ -n "$TOKEN" ]; then
  case "$TOKEN" in REPLACE_WITH*) die "ORG_DESK_TOKEN still holds the example placeholder" ;; esac
  [ "${#TOKEN}" -ge 32 ] || die "ORG_DESK_TOKEN must be at least 32 characters"
  ok "ORG_DESK_TOKEN is set (>= 32 chars)"
else
  warn "ORG_DESK_TOKEN unset: the desk has no bootstrap credential until /org/v1/users is seeded"
fi

KEY_ID="$(env_value ORG_SIGNING_KEY_ID || true)"; KEY_ID="${KEY_ID:-1}"
case "$KEY_ID" in 1|2|3|4|5|6|7|8) ok "ORG_SIGNING_KEY_ID=${KEY_ID}" ;;
  *) die "ORG_SIGNING_KEY_ID must be 1..8 (organizer key table)" ;; esac

ENV_MODE="$(stat -c '%a' "$ENV_FILE")"
case "$ENV_MODE" in 600|400|640|440) ok "env file mode ${ENV_MODE}" ;;
  *) die "env file mode ${ENV_MODE} exposes secrets: chown root:root ${ENV_FILE} && chmod 600 ${ENV_FILE}" ;; esac
[ "$(stat -c '%u' "$ENV_FILE")" -eq 0 ] \
  || { [ "$(id -u)" -ne 0 ] && warn "not root: the root-ownership check is only enforced by the real install" \
       || die "env file must be owned by root: chown root:root ${ENV_FILE}"; }

# ---------------------------------------------------------------------------
say "prerequisites"
NODE_BIN="${NODE_BIN:-$(command -v node || true)}"
[ -n "$NODE_BIN" ] || die "node not found: install Node.js >= 22.5 (node:sqlite)"
NODE_MAJOR="$("$NODE_BIN" -p 'process.versions.node.split(".")[0]')"
NODE_MINOR="$("$NODE_BIN" -p 'process.versions.node.split(".")[1]')"
if [ "$NODE_MAJOR" -lt 22 ] || { [ "$NODE_MAJOR" -eq 22 ] && [ "$NODE_MINOR" -lt 5 ]; }; then
  die "node $("$NODE_BIN" -v) is too old: node:sqlite needs Node.js >= 22.5"
fi
ok "node $("$NODE_BIN" -v) at ${NODE_BIN} (node:sqlite available)"

for f in "${UNIT_SRC}" "${LOC_SRC}" "${SRC_DIR}/server/org/server.mjs" \
         "${SRC_DIR}/server/org/db.mjs" "${SRC_DIR}/server/org/reports.mjs" \
         "${SRC_DIR}/server/org/announce.mjs" "${SRC_DIR}/server/org/heat.mjs" \
         "${SRC_DIR}/core/reports/report.mjs"; do
  [ -f "$f" ] || die "missing source file: ${f}"
done
ok "source tree complete"

command -v nginx >/dev/null 2>&1 && ok "nginx present" || warn "nginx not found: the include file is installed but not wired"
command -v systemctl >/dev/null 2>&1 && ok "systemd present" || warn "systemctl not found: the unit is installed but not started"
if [ -f "$VHOST" ]; then ok "uplink vhost found at ${VHOST}"; else warn "no ${VHOST}: run deploy/uplink/install.sh first"; fi

if [ "$MODE" = preflight ]; then
  say "preflight complete (nothing changed)"
  exit 0
fi

require_root

# ---------------------------------------------------------------------------
say "service account (${SERVICE_USER})"
if [ "$MODE" = stage-only ]; then
  printf '   skipped (stage-only): the real install creates %s\n' "$SERVICE_USER"
elif id -u "$SERVICE_USER" >/dev/null 2>&1; then
  ok "user exists"
else
  run useradd --system --no-create-home --home-dir "$PREFIX" --shell "$(command -v nologin || echo /usr/sbin/nologin)" "$SERVICE_USER"
  ok "created system user ${SERVICE_USER}"
fi

say "install tree (${PREFIX})"
run install -d "${INSTALL_OWN[@]}" -m 755 "$PREFIX" "$PREFIX/server/org" "$PREFIX/core/reports"
for f in server.mjs db.mjs reports.mjs announce.mjs heat.mjs; do
  run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/server/org/${f}" "${PREFIX}/server/org/${f}"
done
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/core/reports/report.mjs" "${PREFIX}/core/reports/report.mjs"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/deploy/org/RUNBOOK-paragraph.md" "${PREFIX}/RUNBOOK.md"
ok "server + core/reports copied (SQLite data lives in ${DATA_DIR})"

# ---------------------------------------------------------------------------
if [ "$MODE" = stage-only ]; then
  say "stage-only complete (${PREFIX})"
  printf '   next: sudo LINKUP_ORG_PREFIX=%s deploy/org/install.sh\n' "$PREFIX"
  exit 0
fi

say "systemd unit (${UNIT_DST})"
run install -o root -g root -m 644 "$UNIT_SRC" "$UNIT_DST"
run install -d -o root -g root -m 750 /etc/linkup-org
if command -v systemctl >/dev/null 2>&1; then
  run systemctl daemon-reload
  run systemctl enable linkup-org.service
  run systemctl restart linkup-org.service
  if [ "$MODE" != dry-run ]; then
    for _ in $(seq 1 20); do curl -fsS -m 2 "$HEALTH_URL" >/dev/null 2>&1 && break; sleep 0.5; done
    curl -fsS -m 2 "$HEALTH_URL" >/dev/null 2>&1 \
      && ok "GET ${HEALTH_URL} -> $(curl -fsS -m 2 "$HEALTH_URL" | head -c 120)" \
      || warn "no answer on ${HEALTH_URL}: journalctl -u linkup-org -n 50 --no-pager"
  fi
fi

say "nginx include (${LOC_DST})"
if command -v nginx >/dev/null 2>&1 && [ -f "$VHOST" ]; then
  run install -o root -g root -m 644 "$LOC_SRC" "$LOC_DST"
  if [ "$MODE" = dry-run ]; then
    printf '   would: insert "include %s;" inside the server{} block of %s\n' "$LOC_DST" "$VHOST"
  elif grep -qF "include ${LOC_DST};" "$VHOST"; then
    ok "vhost already includes ${LOC_DST}"
  else
    cp "$VHOST" "${VHOST}.bak-$(date +%s)"
    sed -i "0,/^    client_max_body_size/a\\    include ${LOC_DST};   # deploy/org: /org/v1 + /device/v1" "$VHOST"
    ok "include inserted into ${VHOST} (backup kept)"
  fi
  if [ "$MODE" = dry-run ]; then
    printf '   would: nginx -t && systemctl reload nginx\n'
  elif nginx -t; then
    systemctl reload nginx && ok "nginx reloaded"
  else
    warn "nginx -t failed: fix the config, then systemctl reload nginx"
  fi
else
  warn "nginx or the uplink vhost missing: add 'include ${LOC_DST};' to the vhost server{} block by hand"
fi

say "done"
cat <<EOF
   service : systemctl status linkup-org   (journalctl -u linkup-org -f)
   local   : curl -sS ${HEALTH_URL}
   public  : curl -sS -o /dev/null -w '%{http_code}\\n' https://linkup.zuik.us.to/org/v1/health
   desk    : the data endpoints are 404 through nginx on purpose; use the SSH tunnel in RUNBOOK.md
   secrets : ${ENV_FILE} (root:root 0600) -- never in the repository
EOF
