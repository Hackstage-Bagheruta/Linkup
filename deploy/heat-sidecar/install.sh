#!/usr/bin/env bash
# LinkUp heat SIDECAR installer — the missing half of the linkup.zuik.us.to deployment.
#
# THE GAP THIS CLOSES. The origin already serves the organizer desk and its API from deploy/org
# (`server/org/server.mjs` on 127.0.0.1:8788, nginx front door, `/org/v1/heat` a read-only proxy).
# Nothing on that host runs the crowd-heat service the proxy reads, so `GET /org/v1/heat` answers
# `503 {error:"heat_not_deployed", deployed:false, reason:"not_deployed:ECONNREFUSED"}` and
# `/health`, `/crowd`, `/heatmap` answer 404 at the edge. deploy/uplink/ is the STANDALONE uplink
# origin (it installs its own site and its own vhost and must not be run on the organizer host — it
# would take over / and 443). This kit is the sidecar:
#
#   ${ORG_PREFIX}/current/…            the ORGANIZER release payload (no second copy of the code)
#   ${ETC_DIR}/heat.env                0600 root:root — HEAT_SIGNING_SEED_HEX, token, paths
#   ${ETC_DIR}/org_keys.json           0644 — the PUBLIC half only, the uplink's own trust table
#   ${UNIT_DST}                        systemd unit (rendered from linkup-heat.service.in)
#   ${NGINX_DIR}/locations.conf        the phone-facing locations, rendered; pasted by a human
#
# It never edits a live nginx vhost, never rewrites an existing heat.env (only --rotate-seed does),
# never touches /etc/linkup-org/org.env, and makes no network call except a loopback health probe.
#
# Usage:
#   deploy/heat-sidecar/install.sh --preflight      # check the host, change nothing, need no root
#   deploy/heat-sidecar/install.sh --dry-run        # print every action, change nothing
#   sudo deploy/heat-sidecar/install.sh             # install / update in place
#   sudo deploy/heat-sidecar/install.sh --rotate-seed   # mint a new heat signing seed
#   deploy/heat-sidecar/install.sh --stage-only     # run the installer into a staging dir, no root
#   deploy/heat-sidecar/install.sh --print-nginx    # print the snippet to paste, change nothing
#
# Env overrides: LINKUP_ORG_PREFIX (/opt/linkup-org), LINKUP_HEAT_RELEASE (${ORG_PREFIX}/current),
#   LINKUP_HEAT_ETC (/etc/linkup-heat), LINKUP_HEAT_USER (linkup-heat),
#   LINKUP_HEAT_UNIT (/etc/systemd/system/linkup-heat.service),
#   LINKUP_HEAT_NGINX_DIR (/etc/nginx/linkup-heat), LINKUP_ORG_ENV (/etc/linkup-org/org.env),
#   LINKUP_HEAT_STAGE_DIR (root every destination under this dir: no root, no systemd, no nginx),
#   HEAT_PORT (8787).
#
# Exit: 0 installed/unchanged, 1 refused or failed, 2 bad usage. See docs/ops/HEAT-SIDECAR.md.
set -euo pipefail

MODE=install
STAGE_ONLY="${LINKUP_HEAT_STAGE_ONLY:-0}"
ROTATE_SEED=0
case "${1:-}" in
  --preflight) MODE=preflight ;;
  --dry-run) MODE=dry-run ;;
  --stage-only) STAGE_ONLY=1 ;;
  --rotate-seed) ROTATE_SEED=1 ;;
  --print-nginx) MODE=print-nginx ;;
  -h|--help) sed -n '2,38p' "${BASH_SOURCE[0]}"; exit 0 ;;
  "") ;;
  *) echo "unknown argument: $1 (use --preflight, --dry-run, --stage-only, --rotate-seed, --print-nginx or --help)" >&2; exit 2 ;;
esac

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
NODE_BIN="${NODE_BIN:-$(command -v node || true)}"

ORG_PREFIX="${LINKUP_ORG_PREFIX:-/opt/linkup-org}"
RELEASE="${LINKUP_HEAT_RELEASE:-${ORG_PREFIX}/current}"
ORG_ENV="${LINKUP_ORG_ENV:-/etc/linkup-org/org.env}"
ETC_DIR="${LINKUP_HEAT_ETC:-/etc/linkup-heat}"
ENV_FILE="${ETC_DIR}/heat.env"
KEYS_PATH="${ETC_DIR}/org_keys.json"
SERVICE_USER="${LINKUP_HEAT_USER:-linkup-heat}"
UNIT_DST="${LINKUP_HEAT_UNIT:-/etc/systemd/system/linkup-heat.service}"
NGINX_DIR="${LINKUP_HEAT_NGINX_DIR:-/etc/nginx/linkup-heat}"
PORT="${HEAT_PORT:-8787}"
ENV_EXAMPLE="${KIT_DIR}/heat.env.example"
UNIT_SRC="${KIT_DIR}/linkup-heat.service.in"
SNIPPET_SRC="${KIT_DIR}/nginx/linkup-heat.locations.conf"

# --- staging: root every destination under one directory and do no privileged action -----------
if [ -n "${LINKUP_HEAT_STAGE_DIR:-}" ]; then STAGE_ONLY=1; fi
if [ "$STAGE_ONLY" = 1 ]; then
  STAGE="${LINKUP_HEAT_STAGE_DIR:-$(mktemp -d -t linkup-heat-stage-XXXXXX)}"
  ETC_DIR="${STAGE}/etc/linkup-heat"
  ENV_FILE="${ETC_DIR}/heat.env"
  KEYS_PATH="${ETC_DIR}/org_keys.json"
  UNIT_DST="${STAGE}/etc/systemd/system/linkup-heat.service"
  NGINX_DIR="${STAGE}/etc/nginx/linkup-heat"
fi

say() { printf '\n== %s\n' "$*"; }
ok() { printf '   ok   %s\n' "$*"; }
note() { printf '   note %s\n' "$*"; }
warn() { printf '   warn %s\n' "$*" >&2; }
die() { printf '   FAIL %s\n' "$*" >&2; exit 1; }

# Runs a command, or prints it in --dry-run. No secret ever appears in these command lines.
run() {
  if [ "$MODE" = dry-run ]; then
    printf '   would: %s\n' "$*"
    return 0
  fi
  "$@"
}

# Reads `KEY=value` out of an env file without sourcing it (systemd does no expansion, and a human
# may have quoted the value). Prints nothing when the key is absent.
env_get() {
  local key="$1" file="$2" line=""
  [ -f "$file" ] || return 0
  line="$(sed -n "s/^[[:space:]]*${key}=//p" "$file" | tail -n1)"
  line="${line%\'}"; line="${line#\'}"; line="${line%\"}"; line="${line#\"}"
  printf '%s' "$line"
}

# =============================================================================
say "layout"
note "mode            : ${MODE}$([ "$STAGE_ONLY" = 1 ] && printf ' (staged: no root, no systemd, no nginx)')"
note "org release     : ${RELEASE} (entry ${RELEASE}/server/heatmap/server.mjs)"
note "env file        : ${ENV_FILE} (root:root 0600, never in the repository)"
note "public key table: ${KEYS_PATH} (public half only)"
note "service         : ${SERVICE_USER} -> 127.0.0.1:${PORT}"
note "unit            : ${UNIT_DST}"
note "nginx snippet   : ${NGINX_DIR}/locations.conf"

# =============================================================================
say "preflight"
[ -d "$RELEASE" ] || die "${RELEASE} is not a directory: install deploy/org first (docs/ops/ORG-DEPLOY.md), or pass LINKUP_ORG_PREFIX / LINKUP_HEAT_RELEASE"
for f in server/heatmap/server.mjs core/heatmap/heatmap.mjs fixtures/map/heat_zones.json; do
  [ -r "${RELEASE}/${f}" ] || die "${RELEASE}/${f} is missing or unreadable: this release cannot run the heat service"
done
ok "the release payload has the heat service, its core module and the zone table"

[ -n "$NODE_BIN" ] || die "node is not installed"
NODE_MAJOR="$("$NODE_BIN" -p 'process.versions.node.split(".")[0]')"
[ "$NODE_MAJOR" -ge 20 ] || warn "node $("$NODE_BIN" -v) is older than 20; the service is tested on 22"
ok "$("$NODE_BIN" -v) at ${NODE_BIN}"

if [ -f "$ENV_FILE" ]; then
  MODE_BITS="$(stat -c '%a' "$ENV_FILE")"
  case "$MODE_BITS" in
    600|400) ok "existing ${ENV_FILE} is ${MODE_BITS} (kept as it is)" ;;
    *) die "${ENV_FILE} is mode ${MODE_BITS}; a secrets file must be 0600 (chmod 600 it)" ;;
  esac
else
  ok "no ${ENV_FILE} yet: this run generates it"
fi

if [ -f "$ORG_ENV" ]; then ok "organizer env found at ${ORG_ENV}"; else
  warn "no ${ORG_ENV}: the sidecar still runs, but the desk will not read it until ORG_HEAT_URL points here"
fi

if command -v systemctl >/dev/null 2>&1; then ok "systemctl present"; else warn "systemctl unavailable: the unit is written, start it by hand"; fi
if command -v nginx >/dev/null 2>&1; then ok "nginx present"; else warn "nginx unavailable: paste ${NGINX_DIR}/locations.conf by hand"; fi

if [ "$MODE" = preflight ]; then
  printf '\n   preflight only: nothing was changed.\n'
  exit 0
fi
if [ "$MODE" = print-nginx ]; then
  printf '\n'
  sed -e "s|__HEAT_UPSTREAM__|127.0.0.1|g" -e "s|__HEAT_PORT__|${PORT}|g" "$SNIPPET_SRC"
  exit 0
fi

# =============================================================================
say "secrets (${ENV_FILE})"
SEED=""
KEY_ID="1"
if [ -f "$ENV_FILE" ] && [ "$ROTATE_SEED" = 0 ]; then
  SEED="$(env_get HEAT_SIGNING_SEED_HEX "$ENV_FILE")"
  KEY_ID="$(env_get HEAT_SIGNING_KEY_ID "$ENV_FILE")"
  KEY_ID="${KEY_ID:-1}"
  [ -n "$SEED" ] || die "${ENV_FILE} has no HEAT_SIGNING_SEED_HEX; re-run with --rotate-seed to mint one"
  ok "keeping the existing seed (key_id ${KEY_ID}); --rotate-seed mints a new one"
else
  # Default: the desk's own organizer seed, so /org/v1/heat can verify the frame it proxies
  # (upstream_frame_verified: true) and the phones already trust the public half.
  ORG_SEED="$(env_get ORG_SIGNING_SEED_HEX "$ORG_ENV")"
  ORG_KEY_ID="$(env_get ORG_SIGNING_KEY_ID "$ORG_ENV")"
  KEY_ID="${ORG_KEY_ID:-1}"
  if [ -n "$ORG_SEED" ]; then
    SEED="$ORG_SEED"
    ok "using the organizer signing seed from ${ORG_ENV} (key_id ${KEY_ID}): the desk verifies the heat frame"
  else
    SEED="$("$NODE_BIN" -p 'require("node:crypto").randomBytes(32).toString("hex")')"
    warn "no ORG_SIGNING_SEED_HEX in ${ORG_ENV}: generated a SEPARATE heat seed (key_id ${KEY_ID})"
    note "the desk will then re-sign the levels with the organizer key (upstream_frame_verified: false)"
  fi
  TOKEN="$("$NODE_BIN" -p 'require("node:crypto").randomBytes(32).toString("base64url")')"

  render_env() {
    sed -e "s|^HEAT_PORT=.*|HEAT_PORT=${PORT}|" \
        -e "s|^HEAT_SIGNING_KEY_ID=.*|HEAT_SIGNING_KEY_ID=${KEY_ID}|" \
        -e "s|^HEAT_SIGNING_SEED_HEX=.*|HEAT_SIGNING_SEED_HEX='${SEED}'|" \
        -e "s|^HEAT_ORGANIZER_TOKEN=.*|HEAT_ORGANIZER_TOKEN='${TOKEN}'|" \
        "$ENV_EXAMPLE"
    printf 'HEAT_ZONES_PATH=%s\n' "${RELEASE}/fixtures/map/heat_zones.json"
    printf 'HEAT_ORG_KEYS_PATH=%s\n' "$KEYS_PATH"
  }

  if [ "$MODE" = dry-run ]; then
    printf '   would: write %s (0600) with key_id %s and a fresh organizer token\n' "$ENV_FILE" "$KEY_ID"
  else
    mkdir -p "$ETC_DIR"
    if [ "$(id -u)" = 0 ] && [ "$STAGE_ONLY" = 0 ]; then
      install -d -o root -g root -m 755 "$ETC_DIR"
      ( umask 077; render_env > "${ENV_FILE}.new" )
      install -o root -g root -m 600 "${ENV_FILE}.new" "$ENV_FILE"
      rm -f "${ENV_FILE}.new"
    else
      ( umask 077; render_env > "$ENV_FILE" )
      chmod 600 "$ENV_FILE"
    fi
    ok "wrote ${ENV_FILE} (0600)"
  fi
fi

# =============================================================================
say "public key table (${KEYS_PATH})"
PK_HEX=""
if [ "$MODE" = dry-run ]; then
  printf '   would: derive the public half of key_id %s into %s (0644)\n' "$KEY_ID" "$KEYS_PATH"
else
  DERIVED="$("$NODE_BIN" "${KIT_DIR}/keytool.mjs" table "$SEED" "$KEY_ID" "$KEYS_PATH")"
  chmod 644 "$KEYS_PATH" 2>/dev/null || true
  PK_HEX="$(printf '%s' "$DERIVED" | sed -n 's/.*"pk":"\([0-9a-f]*\)".*/\1/p')"
  SRC_ID="$(printf '%s' "$DERIVED" | sed -n 's/.*"src_id":"\([0-9a-f]*\)".*/\1/p')"
  ok "key_id ${KEY_ID} pk ${PK_HEX}"
  note "${SRC_ID} is the BCAST src_id this key signs with"
  note "that pk belongs in a phone build's organizer key table (SPEC §7.2/§8), or a Release phone drops the frame (AUDIT-1)"
fi

# =============================================================================
say "systemd unit (${UNIT_DST})"
if [ "$MODE" = dry-run ]; then
  printf '   would: render %s -> %s\n' "$UNIT_SRC" "$UNIT_DST"
else
  mkdir -p "$(dirname -- "$UNIT_DST")"
  RENDERED="$(mktemp)"
  sed -e "s|__USER__|${SERVICE_USER}|g" \
      -e "s|__RELEASE__|${RELEASE}|g" \
      -e "s|__ENV_FILE__|${ENV_FILE}|g" \
      -e "s|__PORT__|${PORT}|g" "$UNIT_SRC" > "$RENDERED"
  if grep -q '__[A-Z_]*__' "$RENDERED"; then rm -f "$RENDERED"; die "the rendered unit still has a __PLACEHOLDER__"; fi
  if [ "$(id -u)" = 0 ] && [ "$STAGE_ONLY" = 0 ]; then
    install -o root -g root -m 644 "$RENDERED" "$UNIT_DST"
  else
    install -m 644 "$RENDERED" "$UNIT_DST"
  fi
  rm -f "$RENDERED"
  ok "rendered and installed"
fi

if [ "$STAGE_ONLY" = 1 ]; then
  say "nginx locations (${NGINX_DIR}/locations.conf)"
  if [ "$MODE" = dry-run ]; then
    printf '   would: render %s -> %s/locations.conf\n' "$SNIPPET_SRC" "$NGINX_DIR"
  else
    mkdir -p "$NGINX_DIR"
    sed -e "s|__HEAT_UPSTREAM__|127.0.0.1|g" -e "s|__HEAT_PORT__|${PORT}|g" "$SNIPPET_SRC" > "${NGINX_DIR}/locations.conf"
    chmod 644 "${NGINX_DIR}/locations.conf"
    ok "rendered (a human still pastes the include)"
  fi
  say "staged"
  cat <<EOF
   stage : ${STAGE}
   next  : sudo deploy/heat-sidecar/install.sh        (real install on the origin)
EOF
  exit 0
fi

if [ "$(id -u)" = 0 ]; then
  if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
    run useradd --system --no-create-home --home-dir /nonexistent \
      --shell "$(command -v nologin || echo /usr/sbin/nologin)" "$SERVICE_USER"
    ok "created the system user ${SERVICE_USER}"
  else
    ok "system user ${SERVICE_USER} exists"
  fi
fi

say "service"
if command -v systemctl >/dev/null 2>&1; then
  run systemctl daemon-reload
  run systemctl enable linkup-heat.service
  run systemctl restart linkup-heat.service
  if [ "$MODE" != dry-run ]; then
    for _ in $(seq 1 20); do
      if curl -fsS -m 2 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then break; fi
      sleep 0.5
    done
    if HEALTH="$(curl -fsS -m 2 "http://127.0.0.1:${PORT}/health" 2>/dev/null)"; then
      ok "GET http://127.0.0.1:${PORT}/health -> ${HEALTH}"
    else
      warn "the unit did not answer http://127.0.0.1:${PORT}/health yet: journalctl -u linkup-heat -n 50 --no-pager"
    fi
  fi
else
  warn "systemctl unavailable: start it by hand — ${NODE_BIN} ${RELEASE}/server/heatmap/server.mjs"
fi

# =============================================================================
say "nginx locations (${NGINX_DIR}/locations.conf)"
if [ "$MODE" = dry-run ]; then
  printf '   would: render %s -> %s/locations.conf\n' "$SNIPPET_SRC" "$NGINX_DIR"
else
  mkdir -p "$NGINX_DIR"
  RENDERED="$(mktemp)"
  sed -e "s|__HEAT_UPSTREAM__|127.0.0.1|g" -e "s|__HEAT_PORT__|${PORT}|g" "$SNIPPET_SRC" > "$RENDERED"
  if [ "$(id -u)" = 0 ]; then
    install -o root -g root -m 644 "$RENDERED" "${NGINX_DIR}/locations.conf"
  else
    install -m 644 "$RENDERED" "${NGINX_DIR}/locations.conf"
  fi
  rm -f "$RENDERED"
  ok "snippet installed (nginx does not know it yet)"

  INCLUDED=0
  if command -v nginx >/dev/null 2>&1 && grep -rqs "linkup-heat/locations.conf" /etc/nginx/ 2>/dev/null; then INCLUDED=1; fi
  if [ "$INCLUDED" = 1 ]; then
    if [ "$(id -u)" = 0 ] && nginx -t; then
      systemctl reload nginx && ok "nginx reloaded (/health, /crowd, /heatmap, /loc now proxied)"
    else
      warn "the include is present but nginx -t did not pass here; fix it, then: systemctl reload nginx"
    fi
  else
    note "enable it once, inside the linkup.zuik.us.to server { } block:"
    printf '        include %s/locations.conf;\n' "$NGINX_DIR"
    note "then: sudo nginx -t && sudo systemctl reload nginx"
  fi
fi

# =============================================================================
say "done"
HEAT_URL="http://127.0.0.1:${PORT}"
ORG_URL="$(env_get ORG_HEAT_URL "$ORG_ENV")"
if [ -n "$ORG_URL" ] && [ "$ORG_URL" != "$HEAT_URL" ]; then
  warn "ORG_HEAT_URL in ${ORG_ENV} is ${ORG_URL} but the sidecar listens on ${HEAT_URL}: point the desk at the sidecar"
else
  ok "ORG_HEAT_URL matches the sidecar (${HEAT_URL})"
fi
cat <<EOF
   service : systemctl status linkup-heat   (journalctl -u linkup-heat -f)
   local   : curl -sS ${HEAT_URL}/health
   secrets : ${ENV_FILE} (0600) -- never in the repository

   THE ONE THING A HUMAN STILL HAS TO DO (docs/ops/HEAT-SIDECAR.md §4):
     sudo nginx -t && sudo systemctl reload nginx     # after adding the include printed above

   Then, from anywhere on the internet:
     curl -sS https://linkup.zuik.us.to/health                       # 200 {"service":"linkup-uplink",...}
     curl -sS -H "Authorization: Bearer \$ORG_DESK_TOKEN" \\
          https://linkup.zuik.us.to/org/v1/heat                     # 200 {zones:[...]}, not 503 heat_not_deployed
EOF
if [ -n "$PK_HEX" ]; then
  note "pk ${PK_HEX} still has to reach a phone build's organizer key table (SPEC §7.2/§8)"
fi
exit 0
