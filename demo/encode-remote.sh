#!/usr/bin/env bash
# Optional GPU encode path for the DEMO-1 cuts.
#
# The workstation at 192.168.100.93 was NOT reachable from the render box on 2026-12-13:
# TCP 22/445/3389 all returned "No route to host". Do not block on it. Build and keep the
# local libx264 path; enable this later by starting sshd (or a share) on the GPU box and
# adding an SSH key. No secrets belong in this file.
set -euo pipefail

HOST="${1:-192.168.100.93}"
USER="${DEMO_GPU_USER:-linkup}"
DIR="${DEMO_GPU_DIR:-/tmp/linkup-demo}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$HERE/out"

echo "probe $HOST:22"
if ! nc -z -w 2 "$HOST" 22; then
  echo "GPU node unreachable (expected on this host). Use: make -C demo all" >&2
  exit 2
fi

ssh "$USER@$HOST" "command -v ffmpeg && ffmpeg -hide_banner -encoders | grep -E 'h264_nvenc|hevc_nvenc'"
ssh "$USER@$HOST" "mkdir -p '$DIR'"
for f in hero teaser walkthrough; do
  scp "$OUT/$f.mp4" "$USER@$HOST:$DIR/$f.src.mp4"
  ssh "$USER@$HOST" "ffmpeg -y -hide_banner -loglevel error -i '$DIR/$f.src.mp4' -c:v hevc_nvenc -preset p5 -cq 22 -pix_fmt yuv420p -movflags +faststart '$DIR/$f.nvenc.mp4'"
  scp "$USER@$HOST:$DIR/$f.nvenc.mp4" "$OUT/$f.nvenc.mp4"
done
echo "NVENC copies written under demo/out/"
