#!/usr/bin/env bash
# LinkUp uplink installer (HEAT-1 heatmap aggregator + NET-LOC blind mailbox).
#
# Installs, idempotently, on the ORIGIN host:
#   /opt/linkup-uplink/                     the Node server + its data files (read-only at runtime)
#   /opt/linkup-uplink/site/                the static organizer desk served at / (flat assets
#                                           AND organizer-web/, because index.html links them
#                                           relatively)
#   /etc/systemd/system/linkup-uplink.service
#   /etc/nginx/sites-available/linkup-uplink.conf (+ sites-enabled symlink)
#   /etc/nginx/cloudflare-ips.conf          (only if absent: Cloudflare edge ranges)
#
# It refuses to run without a root-only EnvironmentFile holding the real secrets, because the
# server must never start on the public demo key.
#
# Usage:
#   sudo deploy/uplink/install.sh              # install / update in place
#   sudo deploy/uplink/install.sh --dry-run    # print every action, change nothing, need no root
#        deploy/uplink/install.sh --preflight  # check prerequisites only, print PASS/FAIL
#        deploy/uplink/install.sh --stage-only # build the tree under LINKUP_UPLINK_PREFIX only:
#                                             # no systemd, no nginx, no root (test/staging)
#
# See deploy/uplink/RUNBOOK.md. Nothing in this script talks to the network.
set -euo pipefail

SRC_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
PREFIX="${LINKUP_UPLINK_PREFIX:-/opt/linkup-uplink}"
SERVICE_USER="${LINKUP_UPLINK_USER:-linkup-uplink}"
ENV_FILE="${LINKUP_UPLINK_ENV:-/etc/linkup-uplink/uplink.env}"
DOMAIN="${LINKUP_UPLINK_DOMAIN:-linkup.zuik.us.to}"
SITE_DIR="${LINKUP_UPLINK_SITE_DIR:-${PREFIX}/site}"
UNIT_SRC="${SRC_DIR}/deploy/uplink/linkup-uplink.service"
VHOST_SRC="${SRC_DIR}/deploy/uplink/linkup-uplink.conf"
CF_SRC="${SRC_DIR}/deploy/uplink/cloudflare-ips.conf"
UNIT_DST="/etc/systemd/system/linkup-uplink.service"
NGINX_AVAIL="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"
CF_DST="/etc/nginx/cloudflare-ips.conf"
TLS_DIR="/etc/ssl/linkup-uplink"
HEALTH_URL="http://127.0.0.1:8787/health"

MODE=install
case "${1:-}" in
  --dry-run) MODE=dry-run ;;
  --preflight) MODE=preflight ;;
  --stage-only) MODE=stage-only ;;
  -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}"; exit 0 ;;
  "") ;;
  *) echo "unknown argument: $1 (use --dry-run, --preflight, --stage-only or --help)" >&2; exit 2 ;;
esac

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
die() { printf '   FAIL %s\n' "$*" >&2; exit 1; }

# Runs a command, or prints it in --dry-run. Secrets never appear in these command lines.
run() {
  if [ "$MODE" = dry-run ]; then
    printf '   would: %s\n' "$*"
    return 0
  fi
  "$@"
}

# Root ownership matters for the real install; a non-root --stage-only run cannot chown.
if [ "$MODE" = stage-only ] && [ "$(id -u)" -ne 0 ]; then
  INSTALL_OWN=()
else
  INSTALL_OWN=(-o root -g root)
fi

require_root() {
  if [ "$MODE" = dry-run ] || [ "$MODE" = preflight ] || [ "$MODE" = stage-only ]; then
    return 0
  fi
  [ "$(id -u)" -eq 0 ] || die "must run as root: sudo deploy/uplink/install.sh"
}

env_value() { sed -n "s/^[[:space:]]*$1=//p" "$ENV_FILE" | tail -n 1 | sed 's/[[:space:]]*$//'; }
env_has() { grep -qE "^[[:space:]]*$1=[^[:space:]]" "$ENV_FILE"; }

# ---------------------------------------------------------------------------
say "environment file (${ENV_FILE})"
if [ ! -f "$ENV_FILE" ]; then
  cat >&2 <<EOF
   FAIL no environment file at ${ENV_FILE}

   The uplink refuses to start on the public demo signing key, so this script will not
   install anything until the real secrets exist:

     install -d -o root -g root -m 750 /etc/linkup-uplink
     install -o root -g root -m 600 \\
       ${SRC_DIR}/deploy/uplink/linkup-uplink.env.example \\
       ${ENV_FILE}
     editor ${ENV_FILE}      # set HEAT_SIGNING_SEED_HEX + HEAT_ORGANIZER_TOKEN
     sudo ${SRC_DIR}/deploy/uplink/install.sh
EOF
  exit 1
fi
ok "found ${ENV_FILE}"

env_has HEAT_SIGNING_SEED_HEX || die "HEAT_SIGNING_SEED_HEX is missing or empty in ${ENV_FILE}"
env_has HEAT_ORGANIZER_TOKEN || warn "HEAT_ORGANIZER_TOKEN is unset: POST /organizer stays disabled (403 organizer_disabled)"

SEED="$(env_value HEAT_SIGNING_SEED_HEX)"
case "$SEED" in
  REPLACE_WITH*|"") die "HEAT_SIGNING_SEED_HEX still holds the example placeholder" ;;
esac
printf '%s' "$SEED" | grep -qE '^[0-9a-f]{64}$' \
  || die "HEAT_SIGNING_SEED_HEX must be exactly 64 lowercase hex characters (an Ed25519 seed)"
ok "HEAT_SIGNING_SEED_HEX is a 64-hex Ed25519 seed"

TOKEN="$(env_value HEAT_ORGANIZER_TOKEN || true)"
if [ -n "$TOKEN" ]; then
  case "$TOKEN" in
    REPLACE_WITH*) die "HEAT_ORGANIZER_TOKEN still holds the example placeholder" ;;
  esac
  [ "${#TOKEN}" -ge 32 ] || die "HEAT_ORGANIZER_TOKEN must be at least 32 characters"
  ok "HEAT_ORGANIZER_TOKEN is set (>= 32 chars)"
fi

ENV_MODE="$(stat -c '%a' "$ENV_FILE")"
case "$ENV_MODE" in
  600|400|640|440) ok "env file mode ${ENV_MODE}" ;;
  *) die "env file mode ${ENV_MODE} exposes secrets; run: chown root:root ${ENV_FILE} && chmod 600 ${ENV_FILE}" ;;
esac
[ "$(stat -c '%u' "$ENV_FILE")" -eq 0 ] \
  || { [ "$(id -u)" -ne 0 ] && warn "not root: the root-ownership check of ${ENV_FILE} is only enforced by the real install run" \
       || die "env file must be owned by root: chown root:root ${ENV_FILE}"; }

KEY_ID="$(env_value HEAT_SIGNING_KEY_ID || true)"
KEY_ID="${KEY_ID:-1}"
case "$KEY_ID" in
  1|2|3|4|5|6|7|8) ok "HEAT_SIGNING_KEY_ID=${KEY_ID}" ;;
  *) die "HEAT_SIGNING_KEY_ID must be 1..8 (HEATMAP never signs with key_id 0)" ;;
esac

LISTEN_PORT="$(env_value HEAT_PORT || true)"
LISTEN_PORT="${LISTEN_PORT:-8787}"
LISTEN_HOST="$(env_value HEAT_HOST || true)"
LISTEN_HOST="${LISTEN_HOST:-127.0.0.1}"
[ "$LISTEN_HOST" = "127.0.0.1" ] || warn "HEAT_HOST=${LISTEN_HOST} (expected 127.0.0.1 behind nginx)"
HEALTH_URL="http://127.0.0.1:${LISTEN_PORT}/health"

# ---------------------------------------------------------------------------
say "prerequisites"
NODE_BIN="${NODE_BIN:-$(command -v node || true)}"
[ -n "$NODE_BIN" ] || die "node not found: install Node.js >= 18 (for example 'apt-get install nodejs')"
NODE_MAJOR="$("$NODE_BIN" -p 'process.versions.node.split(".")[0]')"
[ "$NODE_MAJOR" -ge 18 ] || die "node $("$NODE_BIN" -v) is too old: Node.js >= 18 required"
ok "node $("$NODE_BIN" -v) at ${NODE_BIN}"

for f in "${UNIT_SRC}" "${VHOST_SRC}" "${CF_SRC}" \
         "${SRC_DIR}/server/heatmap/server.mjs" "${SRC_DIR}/core/heatmap/heatmap.mjs" \
         "${SRC_DIR}/fixtures/map/heat_zones.json" "${SRC_DIR}/fixtures/map/nibiru.geojson" \
         "${SRC_DIR}/organizer-web/index.html"; do
  [ -f "$f" ] || die "missing source file: ${f}"
done
ok "source tree complete"

if command -v systemctl >/dev/null 2>&1; then ok "systemd present"; else warn "systemctl not found: the unit is installed but not started"; fi
if command -v nginx >/dev/null 2>&1; then ok "nginx present"; else warn "nginx not found: the vhost is installed but not enabled"; fi

if [ -f "${TLS_DIR}/origin.crt" ] && [ -f "${TLS_DIR}/origin.key" ]; then
  ok "Cloudflare origin certificate present in ${TLS_DIR}"
else
  warn "no Cloudflare origin certificate in ${TLS_DIR} (origin.crt / origin.key); nginx will not reload"
fi

# Who holds :80/:443 today? On the live origin this is the old static mock (a `python3 -m
# http.server` serves linkup.zuik.us.to today: GET /health answers 404 "*File not found.*").
# nginx cannot bind a port that is already taken, so surface it before the reload fails.
port_owner() { # port -> "pid process" (empty when free or undetectable)
  if command -v ss >/dev/null 2>&1; then
    ss -ltnpH "sport = :$1" 2>/dev/null | sed -n 's/.*users:((\"\([^\"]*\)\",pid=\([0-9]*\).*/\2 \1/p' | head -n1
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | sed -n '2s/^\([^ ]*\) *\([0-9]*\).*/\2 \1/p' | head -n1
  fi
}
for want_port in 80 443; do
  holder="$(port_owner "$want_port")"
  if [ -z "$holder" ]; then
    ok "port ${want_port} is free for nginx"
  else
    holder_pid="${holder%% *}"
    holder_name="${holder#* }"
    case "$holder_name" in
      nginx*)
        ok "port ${want_port} already served by ${holder_name} (pid ${holder_pid}) - nginx, reload is enough" ;;
      *)
        warn "port ${want_port} is held by ${holder_name} (pid ${holder_pid}), NOT nginx: nginx cannot bind it. Stop that process first (it is the old static mock, e.g. 'python3 -m http.server'), or move nginx to another port. See RUNBOOK.md section 4.0." ;;
    esac
  fi
done

if [ "$MODE" = preflight ]; then
  say "preflight complete (nothing was changed)"
  exit 0
fi

require_root

# ---------------------------------------------------------------------------
say "service account (${SERVICE_USER})"
if [ "$MODE" = stage-only ]; then
  printf '   skipped (stage-only): the real install creates the system user %s\n' "$SERVICE_USER"
elif id -u "$SERVICE_USER" >/dev/null 2>&1; then
  ok "user exists"
else
  NOLOGIN="$(command -v nologin || echo /usr/sbin/nologin)"
  run useradd --system --no-create-home --home-dir "$PREFIX" --shell "$NOLOGIN" "$SERVICE_USER"
  ok "created system user ${SERVICE_USER}"
fi

# ---------------------------------------------------------------------------
say "install tree (${PREFIX})"
run install -d "${INSTALL_OWN[@]}" -m 755 \
  "${PREFIX}" "${PREFIX}/server/heatmap" "${PREFIX}/core/heatmap" \
  "${PREFIX}/fixtures/map" "${PREFIX}/ios/LinkUp/Resources" \
  "${SITE_DIR}" "${SITE_DIR}/organizer-web" "${SITE_DIR}/fixtures/map"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/server/heatmap/server.mjs" "${PREFIX}/server/heatmap/server.mjs"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/server/heatmap/README.md" "${PREFIX}/server/heatmap/README.md"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/core/heatmap/heatmap.mjs" "${PREFIX}/core/heatmap/heatmap.mjs"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/fixtures/map/heat_zones.json" "${PREFIX}/fixtures/map/heat_zones.json"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/fixtures/map/nibiru.geojson" "${PREFIX}/fixtures/map/nibiru.geojson"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/deploy/uplink/RUNBOOK.md" "${PREFIX}/RUNBOOK.md"
ok "server, core, fixtures and runbook copied"

say "static organizer desk (${SITE_DIR})"
# organizer-web/index.html references styles.css and app.js RELATIVELY and app.js imports
# ./domain.js + ./api.js + ./poll.js, so when index.html is the document of "/" the browser asks for
# /styles.css, /app.js, /domain.js, /api.js, /poll.js. Those files are therefore staged flat at the
# site root as well as under /organizer-web/ (the vhost whitelists exactly those flat names).
# ORG-WEB: mock-service.js is gone, api.js and poll.js replace it.
for asset in index.html styles.css app.js domain.js api.js poll.js; do
  if [ -f "${SRC_DIR}/organizer-web/${asset}" ]; then
    run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/organizer-web/${asset}" "${SITE_DIR}/${asset}"
    run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/organizer-web/${asset}" "${SITE_DIR}/organizer-web/${asset}"
  else
    warn "organizer-web/${asset} is missing from the source tree"
  fi
done
[ -f "${SRC_DIR}/organizer-web/README.md" ] \
  && run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/organizer-web/README.md" "${SITE_DIR}/organizer-web/README.md"
run install "${INSTALL_OWN[@]}" -m 644 "${SRC_DIR}/fixtures/map/nibiru.geojson" "${SITE_DIR}/fixtures/map/nibiru.geojson"
ok "desk assets staged flat at ${SITE_DIR}/ and under ${SITE_DIR}/organizer-web/ (read-only at runtime)"

# ---------------------------------------------------------------------------
say "org-key trust table (${PREFIX}/ios/LinkUp/Resources/org_keys.json)"
if [ "${LINKUP_UPLINK_KEEP_ORG_KEYS:-0}" = "1" ]; then
  warn "LINKUP_UPLINK_KEEP_ORG_KEYS=1: leaving the existing trust table untouched"
else
  if [ "$MODE" = dry-run ]; then
    printf '   would: derive the public key from HEAT_SIGNING_SEED_HEX and write key_id=%s\n' "$KEY_ID"
  else
    PUBKEY="$(HEAT_SIGNING_SEED_HEX="$SEED" "$NODE_BIN" --input-type=module -e \
      "import { keyFromSeed } from '${PREFIX}/core/heatmap/heatmap.mjs';
       process.stdout.write(keyFromSeed(process.env.HEAT_SIGNING_SEED_HEX).publicKey.toString('hex'));")"
    printf '%s' "$PUBKEY" | grep -qE '^[0-9a-f]{64}$' || die "could not derive the public key from the seed"
    TMP_TABLE="$(mktemp)"
    printf '[{"key_id":%s,"pk":"%s","label":"%s"}]\n' "$KEY_ID" "$PUBKEY" "$DOMAIN" > "$TMP_TABLE"
    install "${INSTALL_OWN[@]}" -m 644 "$TMP_TABLE" "${PREFIX}/ios/LinkUp/Resources/org_keys.json"
    rm -f "$TMP_TABLE"
    ok "trust table holds key_id=${KEY_ID} pk=${PUBKEY}"
    printf '   ==> give this public key to the app builds (organizer key import, key_id %s)\n' "$KEY_ID"
  fi
fi

# ---------------------------------------------------------------------------
if [ "$MODE" = stage-only ]; then
  say "stage-only complete (${PREFIX})"
  cat <<EOF
   tree    : ${PREFIX}
   site    : ${SITE_DIR} (flat desk assets + organizer-web/ + fixtures/map/nibiru.geojson)
   note    : no systemd unit, no nginx vhost, no root-owned path was touched
   next    : sudo LINKUP_UPLINK_PREFIX=${PREFIX} deploy/uplink/install.sh   (real install)
EOF
  exit 0
fi

say "systemd unit (${UNIT_DST})"
run install -o root -g root -m 644 "${UNIT_SRC}" "${UNIT_DST}"
if command -v systemctl >/dev/null 2>&1; then
  run systemctl daemon-reload
  run systemctl enable linkup-uplink.service
  run systemctl restart linkup-uplink.service
  if [ "$MODE" != dry-run ]; then
    for _ in $(seq 1 20); do
      if curl -fsS -m 2 "$HEALTH_URL" >/dev/null 2>&1; then break; fi
      sleep 0.5
    done
    if curl -fsS -m 2 "$HEALTH_URL" >/dev/null 2>&1; then
      ok "GET ${HEALTH_URL} -> $(curl -fsS -m 2 "$HEALTH_URL")"
    else
      warn "the unit did not answer ${HEALTH_URL} yet: journalctl -u linkup-uplink -n 50 --no-pager"
    fi
  fi
else
  warn "systemctl unavailable: start the unit manually"
fi

# ---------------------------------------------------------------------------
say "nginx vhost"
if command -v nginx >/dev/null 2>&1; then
  if [ ! -f "$CF_DST" ]; then
    run install -o root -g root -m 644 "${CF_SRC}" "$CF_DST"
    ok "installed Cloudflare edge ranges at ${CF_DST} (refresh from cloudflare.com/ips-v4)"
  else
    ok "keeping the existing ${CF_DST} (refresh it manually if Cloudflare changed ranges)"
  fi

  VHOST_TMP="$(mktemp)"
  sed -e "s/server_name linkup\.zuik\.us\.to;/server_name ${DOMAIN};/" \
      -e "s#root __SITE_ROOT__;#root ${SITE_DIR};#" "${VHOST_SRC}" > "$VHOST_TMP"
  # `http2 on;` exists from nginx 1.25.1 only; older builds (Debian 12 ships 1.22) need the
  # deprecated-but-valid `listen ... ssl http2` form instead of a fatal unknown directive.
  NGINX_VERSION="$(nginx -v 2>&1 | sed -n 's#^nginx version: nginx/##p')"
  if [ -n "$NGINX_VERSION" ] && [ "$(printf '%s\n%s\n' '1.25.1' "$NGINX_VERSION" | sort -V | head -n1)" != '1.25.1' ]; then
    sed -i -e 's/^\( *\)listen 443 ssl;$/\1listen 443 ssl http2;/' \
           -e 's/^\( *\)listen \[::\]:443 ssl;$/\1listen [::]:443 ssl http2;/' \
           -e '/^ *http2 on;$/d' "$VHOST_TMP"
    ok "nginx ${NGINX_VERSION}: using the legacy 'listen ... ssl http2' form"
  else
    ok "nginx ${NGINX_VERSION:-unknown}: keeping 'http2 on;'"
  fi
  run install -o root -g root -m 644 "$VHOST_TMP" "${NGINX_AVAIL}/linkup-uplink.conf"
  rm -f "$VHOST_TMP"
  run ln -sfn "${NGINX_AVAIL}/linkup-uplink.conf" "${NGINX_ENABLED}/linkup-uplink.conf"
  ok "vhost installed for ${DOMAIN} -> 127.0.0.1:${LISTEN_PORT}"

  if [ -f "${TLS_DIR}/origin.crt" ] && [ -f "${TLS_DIR}/origin.key" ]; then
    if [ "$MODE" = dry-run ]; then
      printf '   would: nginx -t && systemctl reload nginx\n'
    elif nginx -t; then
      systemctl reload nginx && ok "nginx reloaded"
    else
      warn "nginx -t failed: fix the config, then 'systemctl reload nginx'"
    fi
  else
    warn "skipping reload: drop the Cloudflare origin certificate at ${TLS_DIR}/origin.crt and ${TLS_DIR}/origin.key, then nginx -t && systemctl reload nginx"
  fi
else
  warn "nginx unavailable: copy deploy/uplink/linkup-uplink.conf by hand"
fi

# ---------------------------------------------------------------------------
say "done"
cat <<EOF
   service : systemctl status linkup-uplink   (journalctl -u linkup-uplink -f)
   local   : curl -sS ${HEALTH_URL}
   public  : curl -sS -o /dev/null -w '%{http_code}\\n' https://${DOMAIN}/health   (after DNS + certificate)
   secrets : ${ENV_FILE} (root:root 0600) -- never in the repository

   Remaining manual steps: see ${PREFIX}/RUNBOOK.md
EOF
