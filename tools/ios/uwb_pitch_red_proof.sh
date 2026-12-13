#!/usr/bin/env bash
# UWB-MEASURED-PITCH (31bc4253) — the RED PROOF, as two compiled programs and two exit codes.
#
# The claim under test is one sentence: "for a flat phone and a peer that is 2 m out and 1.2 m up and 45 degrees off
# the phone's axis, the Find arrow is right to better than 0.01 degrees". It is asserted twice, against the same
# geometry, on two versions of the product code:
#
#   OLD  `public enum UWBDirectionMath` extracted VERBATIM with `git show <base>:...RadarUWBCoordinator.swift`
#        (the only pitch it knows is the 45 degree constant) — the assertion must FAIL;
#   NEW  `ios/LinkUp/Radar/UWBFindBearing.swift` + `FindCompass.swift` from the working tree, compiled with the
#        same harness stubs the pure lane uses, with the pitch measured from gravity — the assertion must PASS.
#
# Nothing here is a retyped copy of the projection: the old enum is sliced out of git at run time, and the new path is
# the file that ships. Linux-only on purpose (no Xcode): Foundation + swiftc, the same toolchain the CI pure lane uses.
#
#   bash tools/ios/uwb_pitch_red_proof.sh                       # compare against origin/feat/field-build-all
#   BASE=origin/main bash tools/ios/uwb_pitch_red_proof.sh      # or any other base
#   bash tools/ios/uwb_pitch_red_proof.sh --keep                # leave the generated programs in $TMPDIR
#
# Exit 0 means "the defect is real on the base AND removed here" — i.e. the two runs disagree in the expected
# direction. Exit 1 means the proof did not demonstrate that (base unexpectedly green, or this tree unexpectedly red),
# which is a signal, not a failure of the code under test.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
base=${BASE:-origin/feat/field-build-all}
keep=0
[ "${1:-}" = "--keep" ] && keep=1
work=${TMPDIR:-/tmp}/uwb-pitch-red-proof-$$
mkdir -p "$work/old" "$work/new"

cleanup() { [ "$keep" -eq 0 ] && rm -rf "$work"; return 0; }
trap cleanup EXIT

echo "repo     : $repo_root"
echo "base     : $base ($(git -C "$repo_root" rev-parse --short "$base" 2>/dev/null || echo 'not a commit'))"
echo "branch   : $(git -C "$repo_root" rev-parse --short HEAD) $(git -C "$repo_root" rev-parse --abbrev-ref HEAD)"
echo "work dir : $work"
echo

# ---------------------------------------------------------------------------------------------------------------
# Shared geometry, identical for both programs, so the only variable is the code that projects it.
# ---------------------------------------------------------------------------------------------------------------
cat > "$work/geometry.swift" <<'SWIFT'
import Foundation

let DEG = 180.0 / Double.pi

/// Fold into (-180, 180].
func wrap180(_ d: Double) -> Double {
    var v = d.truncatingRemainder(dividingBy: 360.0)
    if v > 180 { v -= 360 }
    if v <= -180 { v += 360 }
    return v
}

/// The NI device-frame direction of a peer at `azimuthDeg` off the phone's axis and `elevationDeg` above it, seen by a
/// phone held at `pitchDeg` back from flat. Same construction as `deviceDirection` in
/// tools/ranging/bearing_error_budget.mjs and in RadarUWBPitchTests, so a number printed here can be compared with a
/// row there.
func deviceDirection(azimuthDeg: Double, elevationDeg: Double, pitchDeg: Double) -> SIMD3<Float> {
    let a = azimuthDeg / DEG, e = elevationDeg / DEG, p = pitchDeg / DEG
    return SIMD3<Float>(
        Float(cos(e) * sin(a)),
        Float(cos(e) * cos(a) * cos(p) + sin(e) * sin(p)),
        Float(-cos(e) * cos(a) * sin(p) + sin(e) * cos(p))
    )
}

// THE FIELD GEOMETRY (field report + `bearing_error_budget.mjs --row pitch_projection`): the friend is 2 m away
// horizontally and 1.2 m above the phone, 45 degrees off the phone's axis, and the phone is held FLAT — which is what
// a user does to read the arrow. True azimuth = 45 degrees.
let trueAzimuthDeg = 45.0
let elevationDeg = atan(1.2 / 2.0) * DEG
let truePitchDeg = 0.0
let direction = deviceDirection(azimuthDeg: trueAzimuthDeg, elevationDeg: elevationDeg, pitchDeg: truePitchDeg)
SWIFT

# ---------------------------------------------------------------------------------------------------------------
# OLD: the shipped projection, sliced out of the base commit at run time.
# ---------------------------------------------------------------------------------------------------------------
git -C "$repo_root" show "$base:ios/LinkUp/Radar/RadarUWBCoordinator.swift" > "$work/base_coordinator.swift"
python3 - "$work" <<'PY'
import sys
work = sys.argv[1]
src = open(work + '/base_coordinator.swift').read()
head = 'public enum UWBDirectionMath {'
tail = '    /// Converts a `PrecisionObservation` + current compass heading'
if head not in src or tail not in src:
    sys.exit('the base file does not have the expected UWBDirectionMath block; is BASE the pre-fix tree?')
enum = src[src.index(head):src.index(tail)].rstrip() + '\n}\n'
open(work + '/old/OldDirectionMath.swift', 'w').write(
    'import Foundation\n'
    '// VERBATIM from `git show ' + '$base' + ':ios/LinkUp/Radar/RadarUWBCoordinator.swift` — the members of\n'
    '// UWBDirectionMath up to (not including) `directionSource`, which needs PrecisionObservation/RadarDirectionSource\n'
    '// and is not where the pitch term lives.\n' + enum)
PY

cat > "$work/old/main.swift" <<'SWIFT'
import Foundation

/// Transcribed from `ios/LinkUp/Signal/RadarDirection.swift` (imports CoreGraphics, no Linux module): three lines,
/// identical to the harness stub the pure lane uses, so the old enum compiles unchanged.
enum RadarDirectionMath {
    public static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360.0)
        let positive = rem < 0 ? rem + 360.0 : rem
        if positive >= 360.0 || positive == 0.0 { return 0.0 }
        return positive
    }
}

var failures = 0
func check(_ ok: Bool, _ what: String, _ detail: String) {
    print("\(ok ? "PASS" : "FAIL")  \(what): \(detail)")
    if !ok { failures += 1 }
}

let azimuth = UWBDirectionMath.relativeAzimuthDegrees(from: direction)
let error = azimuth.map { abs(wrap180($0 - trueAzimuthDeg)) } ?? .nan
print("PRE-FIX code, phone flat, peer 2 m out / 1.2 m up / 45 deg off-axis")
print(String(format: "  azimuth from the shipped constant: %.4f deg (truth %.1f) -> error %.4f deg",
             azimuth ?? .nan, trueAzimuthDeg, error))
check(truePitchDeg == 0.0, "sanity", "the phone in this geometry is flat")
check(error < 0.01, "CLAIM: the arrow is right at a flat hold", String(format: "error %.4f deg < 0.01", error))
print(failures == 0 ? "RESULT: PASS on the pre-fix code (unexpected)" : "RESULT: RED, \(failures) assertion(s) failed")
exit(failures == 0 ? 0 : 1)
SWIFT

# ---------------------------------------------------------------------------------------------------------------
# NEW: the file that ships, plus the same stubs the pure lane compiles it with.
# ---------------------------------------------------------------------------------------------------------------
cp "$repo_root/ios/LinkUp/Radar/UWBFindBearing.swift" "$repo_root/ios/LinkUp/Signal/FindCompass.swift" "$work/new/"
# The stubs are reused from the pure lane so this proof cannot drift from it: same transcription of RadarDirectionMath
# and Radar6. Generate them by running the pure-lane script once and keeping its harness.
stubs=$(ls -dt "${TMPDIR:-/tmp}"/uwb-spike-pure-*/Sources/LinkUp/HarnessStubs.swift 2>/dev/null | head -1 || true)
if [ -z "${stubs:-}" ]; then
    echo "generating the pure-lane harness once (for HarnessStubs.swift)..."
    bash "$repo_root/tools/ios/uwb_spike_pure_tests.sh" >/dev/null 2>&1 || true
    stubs=$(ls -dt "${TMPDIR:-/tmp}"/uwb-spike-pure-*/Sources/LinkUp/HarnessStubs.swift 2>/dev/null | head -1 || true)
fi
if [ -z "${stubs:-}" ]; then
    echo "could not find HarnessStubs.swift; run tools/ios/uwb_spike_pure_tests.sh first" >&2
    exit 2
fi
cp "$stubs" "$work/new/HarnessStubs.swift"

cat > "$work/new/main.swift" <<'SWIFT'
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String, _ detail: String) {
    print("\(ok ? "PASS" : "FAIL")  \(what): \(detail)")
    if !ok { failures += 1 }
}

// The fix: the pitch comes from gravity instead of from a constant.
let gravity = SIMD3<Double>(0, -sin(truePitchDeg / DEG), -cos(truePitchDeg / DEG))
let attitude = UWBDeviceAttitude.fromGravity(gravity)
let azimuth = UWBFindAzimuth.relativeDegrees(from: direction, attitude: attitude)
let error = azimuth.map { abs(wrap180($0 - trueAzimuthDeg)) } ?? .nan
print("FIXED code, phone flat, peer 2 m out / 1.2 m up / 45 deg off-axis")
print(String(format: "  attitude: %@   pitch %.4f deg", attitude.debugValue, attitude.pitchRadians * DEG))
print(String(format: "  azimuth from the MEASURED pitch: %.4f deg (truth %.1f) -> error %.4f deg",
             azimuth ?? .nan, trueAzimuthDeg, error))
check(attitude.isMeasured, "sanity", "a real gravity vector is used as measured")
check(error < 0.01, "CLAIM: the arrow is right at a flat hold", String(format: "error %.4f deg < 0.01", error))

// The same claim stated as the defect it removes: the constant is what the old code had.
let assumedError = UWBFindAzimuth.relativeDegrees(from: direction, attitude: .defaultAssumed)
    .map { abs(wrap180($0 - trueAzimuthDeg)) } ?? .nan
check(assumedError > 20, "the 45 deg constant is badly wrong here", String(format: "%.2f deg", assumedError))
print(failures == 0 ? "RESULT: GREEN, 0 assertion(s) failed" : "RESULT: RED, \(failures) assertion(s) failed")
exit(failures == 0 ? 0 : 1)
SWIFT

echo "--- compiling both programs"
swiftc -O -o "$work/old/probe" "$work/geometry.swift" "$work/old/OldDirectionMath.swift" "$work/old/main.swift"
swiftc -O -o "$work/new/probe" "$work/geometry.swift" "$work/new/HarnessStubs.swift" \
    "$work/new/UWBFindBearing.swift" "$work/new/FindCompass.swift" "$work/new/main.swift"
echo

echo "=== OLD (base $base) ==="
set +e
"$work/old/probe"; old_rc=$?
echo "exit $old_rc"
echo
echo "=== NEW (this tree) ==="
"$work/new/probe"; new_rc=$?
echo "exit $new_rc"
set -e
echo

if [ "$old_rc" -eq 1 ] && [ "$new_rc" -eq 0 ]; then
    echo "PROOF: the field geometry is wrong on the base and right here (old exit 1, new exit 0)."
    exit 0
fi
echo "NO PROOF: expected old exit 1 / new exit 0, got old $old_rc / new $new_rc." >&2
exit 1
