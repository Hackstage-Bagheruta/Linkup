#!/usr/bin/env bash
# FIND-DIRECTION-UI-TRUTH (task b38e79f6) — the RED PROOF, as two compiled programs and two exit codes.
#
# Both programs are handed the same two field scenarios, both taken from the iPhone 15 Pro / 15 Pro Max report
# (`NINearbyObject.direction` nil: `uwb_caps direction=false, precise_distance=true`), and both assert the same two
# sentences about what the Find screen may draw:
#
#   CLAIM 1  "a held (solved) bearing that is 6 s old is not drawn as an arrow, and the measured distance stays."
#   CLAIM 2  "a distance-only UWB row does not hide a plot that can point at the same friend."
#
#   OLD  `git show <base>:ios/LinkUp/Radar/UWBFindBearing.swift` + `.../Signal/FindCompass.swift`, driven the way the
#        shipped call sites drive them — both claims must FAIL;
#   NEW  the files in this working tree, driven through `UWBFindFeed.choose` and the two-age `UWBFindFeed.plot` —
#        both claims must PASS.
#
# Nothing is retyped: the old product code is sliced out of git at run time, and the new side is the file that ships.
# The harness stubs are the same transcription the pure lane uses (`tools/ios/find_direction_ui_geometry_tests.sh`),
# so this proof cannot drift from it.
#
#   bash tools/ios/find_direction_red_proof.sh                    # compare against origin/feat/field-build-all
#   BASE=origin/main bash tools/ios/find_direction_red_proof.sh   # or any other base
#   bash tools/ios/find_direction_red_proof.sh --keep             # leave the generated programs in $TMPDIR
#
# Exit 0 means "the defect is real on the base AND removed here". Exit 1 means the proof did not demonstrate that
# (base unexpectedly green, or this tree unexpectedly red) — a signal, not a failure of the code under test.
set -euo pipefail

if ! command -v swiftc >/dev/null 2>&1; then
    echo "FAIL no swiftc on PATH: install a Swift toolchain (see tools/ios/find_direction_ui_geometry_tests.sh)" >&2
    exit 2
fi

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
base=${BASE:-origin/feat/field-build-all}
keep=0
[ "${1:-}" = "--keep" ] && keep=1
work=${TMPDIR:-/tmp}/find-direction-red-proof-$$
mkdir -p "$work/old" "$work/new"

cleanup() { [ "$keep" -eq 0 ] && rm -rf "$work"; return 0; }
trap cleanup EXIT

echo "repo     : $repo_root"
echo "base     : $base ($(git -C "$repo_root" rev-parse --short "$base" 2>/dev/null || echo 'not a commit'))"
echo "branch   : $(git -C "$repo_root" rev-parse --short HEAD) $(git -C "$repo_root" rev-parse --abbrev-ref HEAD)"
echo "work dir : $work"
echo

# ---------------------------------------------------------------------------------------------------------------
# Harness stubs: the same two transcriptions the pure lane compiles with (`RadarDirection.swift` needs CoreGraphics,
# `Radar6.swift` pulls LOC-FUSE/RADAR-3 — neither exists in this sandbox).
# ---------------------------------------------------------------------------------------------------------------
cat > "$work/HarnessStubs.swift" <<'STUBS'
// Harness-only transcriptions — NOT product source.
import Foundation

public enum RadarDirectionMath {
    public static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360.0)
        let positive = rem < 0 ? rem + 360.0 : rem
        if positive >= 360.0 || positive == 0.0 { return 0.0 }
        return positive
    }
}

public enum Radar6 {
    public static let compassMaxAccuracyDeg: Double = 45

    public struct Plot: Equatable, Sendable {
        public var bearingDeg: Double
        public var distanceM: Double
        public var haloM: Double
        public var label: String
        public var rssiOverride: Bool = false
        public var gpsDistanceM: Double? = nil
        public var bearingKnown: Bool = true

        public init(bearingDeg: Double, distanceM: Double, haloM: Double, label: String,
                    rssiOverride: Bool = false, gpsDistanceM: Double? = nil, bearingKnown: Bool = true) {
            self.bearingDeg = bearingDeg
            self.distanceM = distanceM
            self.haloM = haloM
            self.label = label
            self.rssiOverride = rssiOverride
            self.gpsDistanceM = gpsDistanceM
            self.bearingKnown = bearingKnown
        }
    }

    public static func listLabel(rssiDistanceM: Double?) -> String {
        guard let d = rssiDistanceM, d.isFinite else { return "close by" }
        return "~\(Int(max(0, d).rounded())) m"
    }
}
STUBS

# ---------------------------------------------------------------------------------------------------------------
# OLD: the shipped product code at $base, sliced out of git.
# ---------------------------------------------------------------------------------------------------------------
git -C "$repo_root" show "$base:ios/LinkUp/Radar/UWBFindBearing.swift" > "$work/old/UWBFindBearing.swift"
git -C "$repo_root" show "$base:ios/LinkUp/Signal/FindCompass.swift" > "$work/old/FindCompass.swift"
git -C "$repo_root" show "$base:ios/LinkUp/Signal/UWBFindDistance.swift" > "$work/old/UWBFindDistance.swift"

cat > "$work/old/main.swift" <<'SWIFT'
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String, _ detail: String) {
    print("\(ok ? "PASS" : "FAIL")  \(what): \(detail)")
    if !ok { failures += 1 }
}

// The field scenario, as the shipped call sites build it (AppState.findCompassPlot + uwbFindPlot).
//
// 1. `direction == nil`, so `RadarUWBCoordinator.bearingFix` hands over the angle the range-rate solver obtained
//    6 s ago while the walker stands still; the only age it has is the NI SAMPLE age (0.1 s).
let heldBearing = 100.0            // solved: friend is 100 deg from north, from the solver
let sampleAgeSeconds = 0.1         // the last NI range arrived 0.1 s ago
let heldAgeSeconds = 6.0           // the solve that produced the angle is 6 s old
let uwbPlot = UWBFindFeed.plot(bearingDeg: heldBearing, distanceM: 2.0, bearingSigmaDeg: 6,
                               ageSeconds: sampleAgeSeconds)!
func steps(_ plot: FindCompass.PlotInput?) -> FindCompass.Output {
    let first = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 10, prev: FindCompass.State(), now: 0)
    return FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 10, prev: first.state, now: 1)
}
let heldOut = steps(uwbPlot)
let heldScreen = FindCompass.screen(heldOut, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10)
var heldArrow = false
if case .arrow = heldScreen { heldArrow = true }
check(!heldArrow, "CLAIM 1: a 6 s old solved angle is not drawn as an arrow",
      "screen = \(heldScreen) (angle age \(heldAgeSeconds) s, sample age \(sampleAgeSeconds) s)")
check(uwbPlot.measuredText == "~2.0 m", "CLAIM 1: the measured distance survives",
      "measuredText = \(uwbPlot.measuredText ?? "nil")")

// 2. NI gives distance and no direction; the friend's RADAR plot (RadarUWBCoordinator.latchedOr) carries the solved
//    bearing from the same radio. The shipped order (`UWBFindSource.preferred`) picks the distance-only UWB row.
let distanceOnly = UWBFindFeed.plot(bearingDeg: .nan, distanceM: 2.3, bearingSigmaDeg: 90, ageSeconds: 0.1)!
let solvedRadar = FindCompass.PlotInput(kind: .point, bearingDeg: 210, bearingKnown: true,
                                        distanceM: 2.3, haloM: UWBFindFeed.haloMeters(distanceM: 2.3, bearingSigmaDeg: 6),
                                        label: "2 m", rssiOverride: false, trueDistanceM: 2.3, measuredText: nil)
let preferred = UWBFindSource.preferred(uwb: true, gps: true, rssi: false)
let chosen: FindCompass.PlotInput? = preferred == .uwb ? distanceOnly : solvedRadar
let chosenOut = steps(chosen)
let chosenScreen = FindCompass.screen(chosenOut, hasFriend: true, headingDeg: 45, headingAccuracyDeg: 10)
var chosenArrow = false
if case .arrow = chosenScreen { chosenArrow = true }
check(chosenArrow, "CLAIM 2: a distance-only UWB row does not hide a pointing plot",
      "preferred = \(preferred?.rawValue ?? "nil"), screen = \(chosenScreen)")
print(failures == 0 ? "RESULT: PASS on the pre-fix code (unexpected)" : "RESULT: RED, \(failures) assertion(s) failed")
exit(failures == 0 ? 0 : 1)
SWIFT

# ---------------------------------------------------------------------------------------------------------------
# NEW: the files in this working tree, with the same two scenarios driven through the new rules.
# ---------------------------------------------------------------------------------------------------------------
cp "$repo_root/ios/LinkUp/Radar/UWBFindBearing.swift" \
   "$repo_root/ios/LinkUp/Signal/FindCompass.swift" \
   "$repo_root/ios/LinkUp/Signal/UWBFindDistance.swift" \
   "$repo_root/ios/LinkUp/Signal/FindArrowTruth.swift" \
   "$work/new/"

cat > "$work/new/main.swift" <<'SWIFT'
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String, _ detail: String) {
    print("\(ok ? "PASS" : "FAIL")  \(what): \(detail)")
    if !ok { failures += 1 }
}

let heldBearing = 100.0
let sampleAgeSeconds = 0.1
let heldAgeSeconds = 6.0
// THE FIX: the fix carries the age of the ANGLE as well as the age of the sample, and `UWBFindFeed.plot` withdraws a
// bearing older than `FindArrowTruth.solvedHoldMaxAgeSec` (the compass's own 5 s exit window).
let uwbPlot = UWBFindFeed.plot(bearingDeg: heldBearing, distanceM: 2.0, bearingSigmaDeg: 6,
                               ageSeconds: sampleAgeSeconds, bearingAgeSeconds: heldAgeSeconds)!
func steps(_ plot: FindCompass.PlotInput?) -> FindCompass.Output {
    let first = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 10, prev: FindCompass.State(), now: 0)
    return FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 10, prev: first.state, now: 1)
}
let heldOut = steps(uwbPlot)
let heldScreen = FindCompass.screen(heldOut, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10)
var heldArrow = false
if case .arrow = heldScreen { heldArrow = true }
check(!heldArrow, "CLAIM 1: a 6 s old solved angle is not drawn as an arrow",
      "screen = \(heldScreen) (angle age \(heldAgeSeconds) s, sample age \(sampleAgeSeconds) s, window \(FindArrowTruth.solvedHoldMaxAgeSec) s)")
check(uwbPlot.measuredText == "~2.0 m", "CLAIM 1: the measured distance survives",
      "measuredText = \(uwbPlot.measuredText ?? "nil")")

let distanceOnly = UWBFindFeed.plot(bearingDeg: .nan, distanceM: 2.3, bearingSigmaDeg: 90, ageSeconds: 0.1)!
let solvedRadar = FindCompass.PlotInput(kind: .point, bearingDeg: 210, bearingKnown: true,
                                        distanceM: 2.3, haloM: UWBFindFeed.haloMeters(distanceM: 2.3, bearingSigmaDeg: 6),
                                        label: "2 m", rssiOverride: false, trueDistanceM: 2.3, measuredText: nil)
// THE FIX: the DIRECTION question is asked of `UWBFindFeed.choose`, which prefers a source that can point.
let chosen = UWBFindFeed.choose(uwb: distanceOnly, gps: solvedRadar, rssi: nil)
let chosenOut = steps(chosen)
let chosenScreen = FindCompass.screen(chosenOut, hasFriend: true, headingDeg: 45, headingAccuracyDeg: 10)
var chosenArrow = false
if case .arrow = chosenScreen { chosenArrow = true }
check(chosenArrow, "CLAIM 2: a distance-only UWB row does not hide a pointing plot",
      "chosen bearing = \(chosen?.bearingDeg ?? .nan) (frozen order says \(UWBFindSource.preferred(uwb: true, gps: true, rssi: false)?.rawValue ?? "nil") for the NUMBER), screen = \(chosenScreen)")
check(chosen?.measuredText == "~2.3 m", "CLAIM 2: the measured copy follows the switch",
      "measuredText = \(chosen?.measuredText ?? "nil")")
print(failures == 0 ? "RESULT: GREEN, 0 assertion(s) failed" : "RESULT: RED, \(failures) assertion(s) failed")
exit(failures == 0 ? 0 : 1)
SWIFT

echo "--- compiling both programs"
swiftc -O -o "$work/old/probe" "$work/HarnessStubs.swift" \
    "$work/old/UWBFindBearing.swift" "$work/old/FindCompass.swift" "$work/old/UWBFindDistance.swift" \
    "$work/old/main.swift"
swiftc -O -o "$work/new/probe" "$work/HarnessStubs.swift" \
    "$work/new/UWBFindBearing.swift" "$work/new/FindCompass.swift" "$work/new/UWBFindDistance.swift" \
    "$work/new/FindArrowTruth.swift" "$work/new/main.swift"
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
    echo "PROOF: both claims fail on the base and hold here (old exit 1, new exit 0)."
    exit 0
fi
echo "NO PROOF: expected old exit 1 / new exit 0, got old $old_rc / new $new_rc." >&2
exit 1
