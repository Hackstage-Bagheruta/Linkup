#!/usr/bin/env bash
# Determinism gate: render the teaser twice from scratch and compare sha256.
#
# A frame is a pure function of (scene, t) — the clock comes from the URL, nothing reads
# Date.now(), no wall-clock animation reaches a frame, and the encoder runs with a pinned
# thread count and bitexact muxing. So the two files must be byte-identical, not merely similar.

set -euo pipefail

DEMO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CUT="${1:-teaser}"
export TMPDIR="${TMPDIR:-$HOME/.cache/tmp}"
if [ "$TMPDIR" = "/tmp" ]; then
  echo "determinism: set TMPDIR=$HOME/.cache/tmp (never /tmp)" >&2
  exit 2
fi
mkdir -p "$TMPDIR"

out=$(node -e "
  const c = require('$DEMO/shots/cuts.json');
  const cut = c.cuts.find((x) => x.id === '$CUT');
  if (!cut) { console.error('no such cut: $CUT'); process.exit(2); }
  process.stdout.write(cut.out);
")
[ -n "$out" ] || { echo "determinism: could not resolve the output path" >&2; exit 2; }

sha() { sha256sum "$1" | cut -d' ' -f1; }

echo "determinism: rendering '$CUT' twice (independent browser, independent encoder)"
node "$DEMO/tools/render.mjs" cut "$CUT" >/dev/null
[ -f "$DEMO/$out" ] || { echo "determinism: first render produced no file" >&2; exit 1; }
first="$TMPDIR/determinism-first.mp4"
cp "$DEMO/$out" "$first"
h1=$(sha "$first")

rm -f "$DEMO/$out"
node "$DEMO/tools/render.mjs" cut "$CUT" >/dev/null
[ -f "$DEMO/$out" ] || { echo "determinism: second render produced no file" >&2; exit 1; }
h2=$(sha "$DEMO/$out")

echo "  run 1  $h1"
echo "  run 2  $h2"
if [ "$h1" != "$h2" ]; then
  echo "determinism: FAIL — the two renders differ" >&2
  exit 1
fi
rm -f "$first"
echo "determinism: PASS — sha256 '$CUT' = $h1 ($(stat -c%s "$DEMO/$out") bytes)"
