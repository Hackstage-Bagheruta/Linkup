#!/usr/bin/env bash
# deploy/org/firewall-test.sh — prove the shipped guard for a non-loopback org bind.
#
# deploy/org/nftables/linkup-org.nft is what keeps a `--bind 0.0.0.0` install from answering
# every host that can route to the port. A rule nobody tested is a comment, so this script
# tests both halves of it: the proxy source must reach the port, everything else must not.
#
# What it does, in order:
#   1  lint          the rule file allows loopback + listed proxies only, rejects the rest, and
#                    carries no 0.0.0.0/0 or ::/0 anywhere
#   2  syntax        `nft -c -f` accepts the file (as root, or in a throwaway netns)
#   3  negative      the rule is LOADED into a throwaway network namespace: a listener on
#                    0.0.0.0:PORT answers from loopback, is REJECTED from a non-allowlisted
#                    address, and answers again once that address is allowlisted. This is the
#                    real test — kernel, nftables, TCP and all.
#   4  exposure      with --target <host:port>, asserts the port is NOT reachable from here
#                    (the Proxmox host -> container check, or the internet -> vhost check).
#                    A reachable port is a FAIL, never a note.
#
# The netns run needs no root and no live host: `unshare -rn` gives a private network stack
# with CAP_NET_ADMIN. When that is unavailable the section is SKIPped with the reason and with
# the command to run by hand — never silently passed.
#
# Usage:
#   deploy/org/firewall-test.sh                       # lint + syntax + the netns negative test
#   deploy/org/firewall-test.sh --target 192.168.100.38:8788
#   deploy/org/firewall-test.sh --port 8788 --rule deploy/org/nftables/linkup-org.nft
#
# Exit: 0 every check passed (SKIPs allowed), 1 at least one failed.
set -uo pipefail

KIT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy/org/lib.sh
. "${KIT_DIR}/lib.sh"

RULE_FILE="${KIT_DIR}/nftables/linkup-org.nft"
PORT=""
TARGET=""
SKIP_NETNS=0
PASS=0; FAIL=0; SKIP=0

while [ $# -gt 0 ]; do
  case "$1" in
    --rule) RULE_FILE="${2:?--rule needs a path}"; shift ;;
    --port) PORT="${2:?--port needs a number}"; shift ;;
    --target) TARGET="${2:?--target needs host:port}"; shift ;;
    --no-netns) SKIP_NETNS=1 ;;
    -h|--help) sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) printf 'unknown argument: %s (try --help)\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

pass() { PASS=$((PASS + 1)); printf '   PASS %-16s %s\n' "$1" "${2:-}"; }
fail() { FAIL=$((FAIL + 1)); printf '   FAIL %-16s %s\n' "$1" "${2:-}"; }
skip() { SKIP=$((SKIP + 1)); printf '   SKIP %-16s %s\n' "$1" "${2:-}"; }

say "rule file"
if [ ! -f "$RULE_FILE" ]; then
  fail "artifact" "no rule file at ${RULE_FILE}"
  say "result"; printf '   %s passed, %s failed, %s skipped\n' "$PASS" "$FAIL" "$SKIP"; exit 1
fi
note "rule ${RULE_FILE}"
RULE_PORT="$(sed -n 's/^define ORG_PORT = \([0-9]\{1,\}\).*/\1/p' "$RULE_FILE" | head -n1)"
[ -n "$PORT" ] || PORT="${RULE_PORT:-$DEFAULT_PORT}"
PROXIES="$(sed -n 's/^define ORG_PROXIES = {\(.*\)}.*/\1/p' "$RULE_FILE" | head -n1)"
note "port ${PORT} (rule says ${RULE_PORT:-unset}), allowlist {${PROXIES}}"

# =========================================================================== 1. lint
say "1. lint: the rule fails closed"
if [ "$RULE_PORT" = "$PORT" ]; then
  pass "port" "the rule guards ORG_PORT ${PORT}, the port install.sh writes"
else
  fail "port" "the rule guards ${RULE_PORT:-nothing} but this deployment listens on ${PORT}: apply it for the right port"
fi
if printf '%s' "$PROXIES" | grep -q '127\.0\.0\.1'; then
  pass "loopback" "loopback is allowlisted (in-host nginx, health probes)"
else
  fail "loopback" "127.0.0.1 is not in ORG_PROXIES: an in-host proxy could not reach the service"
fi
if grep -qE '(^|[^0-9])0\.0\.0\.0/0|::/0' "$RULE_FILE"; then
  fail "wildcard" "the rule contains 0.0.0.0/0 or ::/0: that is the bug it exists to prevent"
else
  pass "wildcard" "no 0.0.0.0/0 and no ::/0 anywhere in the rule"
fi
if grep -qE 'tcp dport \$ORG_PORT counter reject|tcp dport \$ORG_PORT counter drop' "$RULE_FILE"; then
  pass "fail-closed" "a reject/drop for ORG_PORT follows the accepts (anything not allowlisted is refused)"
else
  fail "fail-closed" "no reject/drop rule for ORG_PORT: the chain would accept everything else"
fi
REJECT_LINE="$(grep -nE 'tcp dport \$ORG_PORT counter (reject|drop)' "$RULE_FILE" | head -n1 | cut -d: -f1)"
LAST_ACCEPT="$(grep -nE 'tcp dport \$ORG_PORT .*accept' "$RULE_FILE" | tail -n1 | cut -d: -f1)"
if [ -n "$REJECT_LINE" ] && [ -n "$LAST_ACCEPT" ] && [ "$REJECT_LINE" -gt "$LAST_ACCEPT" ]; then
  pass "ordering" "the reject is after every accept (nft evaluates in order)"
else
  fail "ordering" "the reject is not after the accepts: the allowlist would never be reached"
fi

# =========================================================================== 2. syntax
say "2. syntax: nft accepts the file"
nft_syntax() { # -> 0 accepted, 1 rejected, 2 cannot run here
  if ! command -v nft >/dev/null 2>&1; then return 2; fi
  if [ "$(id -u)" -eq 0 ]; then
    nft -c -f "$RULE_FILE" 2>&1 && return 0
    return 1
  fi
  if command -v unshare >/dev/null 2>&1 && unshare -rn true 2>/dev/null; then
    unshare -rn nft -c -f "$RULE_FILE" 2>&1 && return 0
    return 1
  fi
  return 2
}
NFTOUT="$(nft_syntax)"; NFTRC=$?
if [ "$NFTRC" -eq 0 ]; then
  pass "syntax" "nft -c -f accepted $(basename "$RULE_FILE")"
elif [ "$NFTRC" -eq 2 ]; then
  skip "syntax" "nft is not installed (or not usable without root here): run sudo nft -c -f ${RULE_FILE} on the host"
else
  fail "syntax" "nft rejected the rule: ${NFTOUT:-see nft output above}"
fi

# =========================================================================== 3. negative test
say "3. negative test: the rule is loaded and behaves (throwaway netns)"
if [ "$SKIP_NETNS" = 1 ]; then
  skip "netns" "--no-netns was given"
elif ! command -v unshare >/dev/null 2>&1 || ! unshare -rn true 2>/dev/null; then
  skip "netns" "unshare -rn is unavailable here: run this script on the host (root) or in a container with user namespaces"
elif ! command -v nft >/dev/null 2>&1; then
  skip "netns" "nft is not installed here"
elif ! command -v node >/dev/null 2>&1; then
  skip "netns" "node is not installed here (the listener is a 3-line node http server)"
elif ! command -v ip >/dev/null 2>&1; then
  skip "netns" "ip(8) is not installed here (needed to build the throwaway interface)"
else
  NETNS_OUT="$(
    unshare -rn bash -c '
      set -uo pipefail
      RULE="$1"; PORT="$2"; PROBE_IP="$3"
      TMP="$(mktemp -d)"; trap "rm -rf \"$TMP\"" EXIT
      rc=0
      # a private network stack: loopback plus one non-loopback address to probe from
      ip link set lo up || exit 99
      ip link add orgtest0 type dummy || exit 99
      ip addr add "${PROBE_IP}/24" dev orgtest0 || exit 99
      ip link set orgtest0 up || exit 99
      # the service as the proxy would see it: bound to every address
      node -e "require(\"http\").createServer((q,s)=>s.end(\"guard-ok\")).listen(${PORT},\"0.0.0.0\")" &
      SRV=$!
      trap "kill $SRV 2>/dev/null; rm -rf \"$TMP\"" EXIT
      for _ in $(seq 1 50); do
        (exec 3<>"/dev/tcp/127.0.0.1/${PORT}") 2>/dev/null && break
        sleep 0.1
      done
      probe() { # host -> 0 reachable, 1 refused/dropped
        timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
      }
      load() { # allowlist extra...
        local extra="$1" f="$TMP/rule.nft"
        sed -e "s/^define ORG_PORT = .*/define ORG_PORT = ${PORT}/" \
            -e "s/^define ORG_PROXIES = {.*/define ORG_PROXIES = { 127.0.0.1${extra} }/" "$RULE" > "$f"
        nft -f "$f" 2>"$TMP/nft.err" || { cat "$TMP/nft.err"; return 1; }
      }

      if ! load ""; then echo "LOAD-FAILED"; exit 98; fi
      if probe 127.0.0.1 "$PORT"; then echo "loopback-allowed PASS"; else echo "loopback-allowed FAIL"; rc=1; fi
      if probe "$PROBE_IP" "$PORT"; then
        echo "outsider-rejected FAIL"
        rc=1
      else
        echo "outsider-rejected PASS"
      fi
      # the proxy container joins the allowlist: now it must get through
      if ! load ", ${PROBE_IP}"; then echo "RELOAD-FAILED"; exit 98; fi
      if probe "$PROBE_IP" "$PORT"; then echo "proxy-allowed PASS"; else echo "proxy-allowed FAIL"; rc=1; fi
      exit $rc
    ' bash "$RULE_FILE" "$PORT" "10.99.0.1" 2>&1
  )"
  NETNS_RC=$?
  printf '%s\n' "$NETNS_OUT" | sed 's/^/        /'
  case "$NETNS_OUT" in *LOAD-FAILED*) fail "netns" "the rule would not load into a live kernel (see output above)" ;; esac
  if printf '%s' "$NETNS_OUT" | grep -q 'loopback-allowed PASS'; then
    pass "allowed-source" "loopback reached the listener through the loaded rule"
  else
    fail "allowed-source" "loopback could not reach the listener with the rule loaded"
  fi
  if printf '%s' "$NETNS_OUT" | grep -q 'outsider-rejected PASS'; then
    pass "negative" "a non-allowlisted address was REJECTED on ${PORT} (the rule has teeth)"
  else
    fail "negative" "a non-allowlisted address still reached ${PORT}: the guard does not work"
  fi
  if printf '%s' "$NETNS_OUT" | grep -q 'proxy-allowed PASS'; then
    pass "proxy-source" "the same address reached it once allowlisted (the proxy path is the intended one)"
  else
    fail "proxy-source" "an allowlisted address still could not reach ${PORT}"
  fi
  [ "$NETNS_RC" -eq 0 ] || note "netns run exited ${NETNS_RC}"
fi

# =========================================================================== 4. exposure
say "4. exposure: the port is not reachable from where it must not be"
if [ -z "$TARGET" ]; then
  skip "exposure" "no --target given: re-run with --target <host:port> to prove it from the Proxmox host (or the internet), e.g. --target 192.168.100.38:${PORT}"
else
  THOST="${TARGET%:*}"; TPORT="${TARGET##*:}"
  note "probing ${THOST}:${TPORT} — the expected answer is a refusal"
  if (exec 3<>"/dev/tcp/${THOST}/${TPORT}") 2>/dev/null; then
    fail "exposure" "${THOST}:${TPORT} ANSWERED: the org port is reachable from here - apply deploy/org/nftables/linkup-org.nft, or bind loopback and let nginx proxy"
  else
    pass "exposure" "${THOST}:${TPORT} refused the connection (no reachability from this vantage point)"
  fi
fi

# =========================================================================== result
say "result"
printf '   %s passed, %s failed, %s skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
  printf '   the guard is not proven — do not expose the port until this is green\n'
  exit 1
fi
printf '   the shipped guard is proven for the checks that could run here\n'
exit 0
