#!/usr/bin/env bash
# FIELD-HEATMAP (54de9dae): end-to-end iOS harness against a REAL local server/heatmap/server.mjs.
#
# Starts server/heatmap/server.mjs on a free loopback port with the test org key (key_id=1),
# submits 3 distinct /24 signed POST /crowd uplinks for zone 0 (level 3) so the aggregator
# publishes a non-unknown level, then runs FieldHeatmapEndToEndTests on the iOS simulator
# with TEST_RUNNER_LINKUP_HEAT_TEST_URL pointing at the live local server.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
PORT="${HEAT_TEST_PORT:-18787}"
SIM_UDID="${IOS_SIM_UDID:-B027CAD2-D3E9-48E1-8885-EA895050D8B3}"
DERIVED_DATA="${IOS_DERIVED_DATA:-}"
SERVER_LOG="$(mktemp -t linkup-heat-server.XXXXXX.log)"

cleanup() {
  if [[ -n "${SERVER_PID:-}" ]]; then
    kill "${SERVER_PID}" 2>/dev/null || true
    wait "${SERVER_PID}" 2>/dev/null || true
  fi
  rm -f "${SERVER_LOG}"
}
trap cleanup EXIT

echo "[field-heatmap] Starting local server/heatmap/server.mjs on 127.0.0.1:${PORT}..."
HEAT_HOST="127.0.0.1" \
HEAT_PORT="${PORT}" \
HEAT_ORG_KEYS_PATH="${REPO_ROOT}/server/heatmap/fixtures/org_keys.test.json" \
  node "${REPO_ROOT}/server/heatmap/server.mjs" >"${SERVER_LOG}" 2>&1 &
SERVER_PID=$!

for _ in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -fsS "http://127.0.0.1:${PORT}/health"
echo ""

echo "[field-heatmap] Seeding 3 distinct /24 signed POST /crowd uplinks for zone 0 (level 3)..."
PORT="${PORT}" REPO_ROOT="${REPO_ROOT}" node - <<'NODE'
import crypto from 'node:crypto';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const { signUplink, keyFromSeed } = await import(
  pathToFileURL(path.join(process.env.REPO_ROOT, 'core/heatmap/heatmap.mjs')).href
);

const nowSec = Math.floor(Date.now() / 1000);
const base = `http://127.0.0.1:${process.env.PORT}`;
for (let i = 1; i <= 3; i++) {
  const seedHex = crypto.randomBytes(32).toString('hex');
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const uplink = signUplink({
    zone_id: 0,
    level: 3,
    people_range_bucket: 3,
    window_end: nowSec,
    publicKey,
    privateKey,
  });
  const res = await fetch(`${base}/crowd`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      'cf-connecting-ip': `198.51.${i}.10`,
    },
    body: JSON.stringify(uplink),
  });
  if (res.status !== 204) {
    throw new Error(`seed uplink ${i} failed: HTTP ${res.status} ${await res.text()}`);
  }
}
const heat = await (await fetch(`${base}/heatmap`)).json();
console.log(`[field-heatmap] Seeded snapshot_at=${heat.snapshot_at} frame_bytes=${heat.frame_hex.length / 2}`);
NODE

echo "[field-heatmap] Running FieldHeatmapEndToEndTests against http://127.0.0.1:${PORT}..."
cd "${REPO_ROOT}/ios"
xcodegen generate >/dev/null
DD_ARGS=()
if [[ -n "${DERIVED_DATA}" ]]; then
  DD_ARGS=(-derivedDataPath "${DERIVED_DATA}")
fi
TEST_RUNNER_LINKUP_HEAT_TEST_URL="http://127.0.0.1:${PORT}" \
  xcodebuild test \
    -project LinkUp.xcodeproj \
    -scheme LinkUp \
    -destination "platform=iOS Simulator,id=${SIM_UDID}" \
    "${DD_ARGS[@]}" \
    -only-testing:LinkUpTests/FieldHeatmapEndToEndTests
