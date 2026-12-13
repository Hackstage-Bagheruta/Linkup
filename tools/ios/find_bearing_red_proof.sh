#!/usr/bin/env bash
# FIND-DIRECTION-TELEMETRY (task b38e79f6) — the RED PROOF, as three compiled programs and their exit codes.
#
# The claim under test is one sentence: "the own-velocity solver's answer has a mirror twin, and until this branch
# nothing could say so". It is demonstrated three ways against the same base commit this branch was cut from:
#
#   1. RED    a program that reads `RangeRateBearing.Result.candidates` does not TYPE-CHECK against the base file
#             (`git show <base>:ios/LinkUp/Signal/RangeRateBearing.swift`) — the diagnostic did not exist, so neither
#             could any test of it. This is the honest red for a purely-additive instrumentation change: the tests
#             assert the existence of a number that the base code threw away inside `solveNearField`.
#   2. GREEN  the same program type-checks against the working tree.
#   3. INVARIANT  a probe that uses ONLY the pre-existing API (`solve`, `verdict`, `reason`, `bearingDeg`,
#             `sigmaDeg`) is compiled against BOTH files and its output diffed. Byte-identical output is the proof
#             that the new field changed no decision: same verdict, same refusal reason, same bearing, same sigma on
#             every scene in the sweep.
#
# Nothing is retyped: the old file is sliced out of git at run time and the new one is the file that ships. Linux only
# on purpose (no Xcode): Foundation + swiftc, the same toolchain the CI pure lane uses.
#
#   bash tools/ios/find_bearing_red_proof.sh                    # compare against origin/feat/field-build-all
#   BASE=origin/main bash tools/ios/find_bearing_red_proof.sh   # or any other base
#   bash tools/ios/find_bearing_red_proof.sh --keep             # leave the generated programs in $TMPDIR
#
# Exit 0 means "the diagnostic was absent on the base AND is present and non-invasive here". Exit 1 means the proof did
# not demonstrate that (base unexpectedly green, this tree unexpectedly red, or the decision moved), which is a signal,
# not a failure of the code under test.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
base=${BASE:-origin/feat/field-build-all}
keep=0
[ "${1:-}" = "--keep" ] && keep=1
work=${TMPDIR:-/tmp}/find-bearing-red-proof-$$
mkdir -p "$work/old" "$work/new"

cleanup() { [ "$keep" -eq 0 ] && rm -rf "$work"; return 0; }
trap cleanup EXIT

swiftc_bin=${SWIFTC:-swiftc}
if ! command -v "$swiftc_bin" >/dev/null 2>&1; then
    echo "FAIL no swiftc on PATH: export PATH=\$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:\$PATH" >&2
    exit 2
fi

echo "repo     : $repo_root"
echo "base     : $base ($(git -C "$repo_root" rev-parse --short "$base" 2>/dev/null || echo 'not a commit'))"
echo "branch   : $(git -C "$repo_root" rev-parse --short HEAD) $(git -C "$repo_root" rev-parse --abbrev-ref HEAD)"
echo "work dir : $work"
echo

git -C "$repo_root" show "$base:ios/LinkUp/Signal/RangeRateBearing.swift" > "$work/old/RangeRateBearing.swift"
cp "$repo_root/ios/LinkUp/Signal/RangeRateBearing.swift" "$work/new/RangeRateBearing.swift"

# --- the diagnostic, as the smallest program that needs it --------------------------------------------------------
cat > "$work/reads_candidates.swift" <<'SWIFT'
import Foundation

// The one thing the base code could not answer: which two bearings did this window find, and by how much did the
// winner win. Declared (not executed) so `swiftc -typecheck` accepts it alongside the product file.
enum ReadsCandidates {
    static func read() -> String {
        let result = RangeRateBearing.solve(.init(
            ranges: (0..<25).map { k in
                let t = Double(k) * 0.1
                let dx = 3.0 * sin(40.0 * Double.pi / 180)
                let dy = 3.0 * cos(40.0 * Double.pi / 180) - 1.2 * t
                return RangeRateBearing.RangeSample(t: t, rho: (dx * dx + dy * dy).squareRoot())
            },
            selfVel: (0..<25).map { k in
                RangeRateBearing.VelocitySample(t: Double(k) * 0.1, x: 0, y: 1.2, sigmaMps: 0.08)
            },
            window: 3,
            selfSigmaMps: 0.08,
            peerStationarySigmaMps: 0.3,
            ranging: .init(source: "uwb", sigmaRangeM: 0.05),
            clock: .init(offsetMs: 0, boundMs: 10)
        ))
        guard let candidates: RangeRateBearing.Candidates = result.candidates else { return "none" }
        return "chosen \(candidates.chosenDeg) mirror \(candidates.mirrorDeg) sep \(candidates.separationDeg)"
    }
}
SWIFT

# --- the invariance probe: pre-existing API only, so it compiles on BOTH sides -----------------------------------
cat > "$work/probe.swift" <<'SWIFT'
import Foundation

struct LCG {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(state >> 11) / Double(UInt64(1) << 53)
    }
}

func walk(turnDeg: Double, noiseM: Double) -> RangeRateBearing.Result {
    let bearing = 40.0 * Double.pi / 180
    let peer = (x: 3.0 * sin(bearing), y: 3.0 * cos(bearing))
    var rng = LCG(state: 12_345)
    var ranges: [RangeRateBearing.RangeSample] = []
    var velocity: [RangeRateBearing.VelocitySample] = []
    var sx = 0.0
    var sy = 0.0
    for k in 0..<25 {
        let t = Double(k) * 0.1
        let fraction = Double(k) / 24.0
        let heading = turnDeg * fraction * Double.pi / 180
        let vx = 1.2 * sin(heading)
        let vy = 1.2 * cos(heading)
        velocity.append(.init(t: t, x: vx, y: vy, sigmaMps: 0.08))
        let dx = peer.x - sx
        let dy = peer.y - sy
        let jitter = noiseM == 0 ? 0 : noiseM * (rng.next() - 0.5)
        ranges.append(.init(t: t, rho: (dx * dx + dy * dy).squareRoot() + jitter))
        sx += vx * 0.1
        sy += vy * 0.1
    }
    return RangeRateBearing.solve(.init(
        ranges: ranges, selfVel: velocity, window: 3, selfSigmaMps: 0.08,
        peerStationarySigmaMps: 0.3, ranging: .init(source: "uwb", sigmaRangeM: 0.05),
        clock: .init(offsetMs: 0, boundMs: 10)
    ))
}

@main
enum Sweep {
    static func main() {
        for noise in [0.0, 0.02, 0.05] {
            for turn in [0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 8.0, 12.0, 20.0, 40.0, 90.0] {
                let r = walk(turnDeg: turn, noiseM: noise)
                // Pre-existing API only — no `candidates`, so this file compiles against the base unchanged.
                let bearing = r.bearingDeg.map { String(format: "%.6f", $0) } ?? "nil"
                let sigma = r.sigmaDeg.map { String(format: "%.6f", $0) } ?? "nil"
                print("noise=\(noise) turn=\(turn) verdict=\(r.verdict.rawValue) reason=\(r.reason) "
                    + "bearing=\(bearing) sigma=\(sigma) nPairs=\(r.nPairs) velRefusal=\(r.refusals.velocity)")
            }
        }
    }
}
SWIFT

status=0

echo "== 1. RED: does the base solver expose the mirror candidate? =="
if "$swiftc_bin" -typecheck "$work/old/RangeRateBearing.swift" "$work/reads_candidates.swift" \
        > "$work/old.log" 2>&1; then
    echo "   UNEXPECTED PASS — the base already has the diagnostic; this branch adds nothing to prove."
    status=1
else
    echo "   FAIL (as required) — base rejects the diagnostic:"
    grep -E "error:" "$work/old.log" | sed 's/^/     /' | sort -u | head -5
fi
echo

echo "== 2. GREEN: does this tree expose it? =="
if "$swiftc_bin" -typecheck "$work/new/RangeRateBearing.swift" "$work/reads_candidates.swift" \
        > "$work/new.log" 2>&1; then
    echo "   PASS — the diagnostic type-checks against the shipped file."
else
    echo "   UNEXPECTED FAIL — this tree does not compile the diagnostic:"
    grep -E "error:" "$work/new.log" | sed 's/^/     /' | head -5
    status=1
fi
echo

echo "== 3. INVARIANT: did the diagnostic move any decision? =="
"$swiftc_bin" -O -o "$work/probe-old" "$work/old/RangeRateBearing.swift" "$work/probe.swift" 2> "$work/probe-old.log"
"$swiftc_bin" -O -o "$work/probe-new" "$work/new/RangeRateBearing.swift" "$work/probe.swift" 2> "$work/probe-new.log"
"$work/probe-old" > "$work/old.txt"
"$work/probe-new" > "$work/new.txt"
if diff -u "$work/old.txt" "$work/new.txt" > "$work/diff.txt"; then
    echo "   PASS - $(wc -l < "$work/old.txt" | tr -d ' ') scenes: verdict, reason, bearing, sigma and nPairs are"
    echo "          IDENTICAL on the base and on this branch, so the candidates field is a pure observation."
    echo
    echo "   the sweep (same on both sides):"
    awk '{ printf "     %s\n", $0 }' "$work/old.txt" | head -14
    echo "     ... ($(wc -l < "$work/old.txt" | tr -d ' ') lines total)"
else
    echo "   UNEXPECTED — the decision moved; the diagnostic is not additive:"
    sed 's/^/     /' "$work/diff.txt" | head -20
    status=1
fi
echo

if [ "$status" -eq 0 ]; then
    echo "RESULT: PASS - the mirror candidate was unobservable on $base and is observable here, with no decision changed."
else
    echo "RESULT: FAIL - see above."
fi
exit "$status"
