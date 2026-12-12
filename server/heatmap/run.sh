#!/usr/bin/env bash
# Local HEAT-1 reference server (no production deployment).
set -euo pipefail
cd "$(dirname "$0")"
exec node server.mjs
