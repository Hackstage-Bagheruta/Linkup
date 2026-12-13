#!/usr/bin/env bash
# FIND-DIRECTION-UI-TRUTH (task b38e79f6): the Find screen's direction geometry and arrow-truth rules, with no Xcode.
#
# The field report: on an iPhone 15 Pro / 15 Pro Max `NINearbyObject.direction` is nil (`uwb_caps direction=false,
# precise_distance=true`), so every Find arrow those phones draw is DERIVED — solved from the peer's range stream by
# `RangeRateBearing` (held by `BearingLatch`), or a GPS bearing to the friend's pin. The complaint is "the distance is
# right and the arrow points the wrong way".
#
# What this lane can prove on a Linux host, and therefore what it proves here:
#
#   * the SCREEN ANGLE a solved bearing renders at, for headings 0/45/90/180/270/359/1 (a constant 90° frame error, a
#     180° role inversion, a 0° "no data drawn as north", a degrees/radians offset and a double-subtracted heading all
#     produce a different column, and each one is checked by a hand-written expected value);
#   * that 359 -> 1 crosses north by 2° and never passes through 358 (`ShortestArc`, the number handed to
#     `.rotationEffect` by `ShortestArcRotation`);
#   * bidirectional invariance of positions (`RangeRateBearing.bearingOfVector`), of the solver itself (roles swapped:
#     peer-stationary vs walker-stationary) and of the rendered angles;
#   * that an invalid direction renders as `look_around` / `no_data`, never as a zero-bearing arrow;
#   * that a HELD solved arrow is withdrawn once the solve is older than `FindCompass.arrowExitSec`, while the measured
#     distance stays on screen;
#   * that a distance-only UWB row no longer shadows a plot that can point (`UWBFindFeed.choose`).
#
# NOT provable here, and therefore parsed only: SwiftUI/UIKit do not exist on Linux, so `FindFriendView`,
# `CompassDialView`, `ShortestArcRotation`, `RadarView` are `swiftc -parse`d; and `AppState.swift` /
# `RadarUWBCoordinator.swift` import CoreLocation / NearbyInteraction, so the two call sites that feed this geometry
# are parsed too. Whether `.rotationEffect(+361°)` renders where the identity says it does is the device half.
#
# Usage:  tools/ios/find_direction_ui_geometry_tests.sh
# Needs:  a `swift` executable (Swift 5.9+) + `swiftc`.
#   export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
#   export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64 LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/find-direction-ui-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain (see the header), or run FindDirectionUITruthTests in Xcode" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Nothing here is edited to make it compile.
product_sources=(
    # The screen's geometry: bearing - heading, the wedge gate, the look_around / no_data states.
    "ios/LinkUp/Signal/FindCompass.swift"
    # The number handed to .rotationEffect, and the short-arc contract behind it.
    "ios/LinkUp/Signal/ShortestArc.swift"
    # The arrow-truth rules this task adds: which derived angle may be drawn, and until when.
    "ios/LinkUp/Signal/FindArrowTruth.swift"
    # The distance copy / provenance / source order rules Find reads (FIND-DISTANCE-TRUTH).
    "ios/LinkUp/Signal/UWBFindDistance.swift"
    # The one place a UWB fix becomes a Find plot, plus UWBFindFeed.choose (direction preference).
    "ios/LinkUp/Radar/UWBFindBearing.swift"
    # The held (solved) bearing and its age.
    "ios/LinkUp/Signal/BearingLatch.swift"
    # The solver, for the role-swapped reciprocity test.
    "ios/LinkUp/Signal/RangeRateBearing.swift"
    # The DEBUG Find-path line that names the arrow's origin and age.
    "ios/LinkUp/Signal/FindPathStatus.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/FindDirectionUITruthTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# STUBS — the only file here that is not copied from the repo: exactly the members `FindCompass` / `UWBFindBearing`
# read from two files Linux cannot compile (`RadarDirection.swift` imports CoreGraphics, `Radar6.swift` pulls in
# LOC-FUSE/RADAR-3). Same transcription as `tools/ios/uwb_spike_pure_tests.sh`, so the two lanes cannot disagree about
# what `normalizeDegrees` does — and `RangeRateBearing.bearingOfVector` (real product code, above) is what the position
# geometry is computed with, not this stub.
cat > "$work/Sources/LinkUp/HarnessStubs.swift" <<'STUBS'
// Harness-only transcriptions — NOT product source, and not copied from the repo.
import Foundation

/// Transcribed from `ios/LinkUp/Signal/RadarDirection.swift:130` (imports CoreGraphics, no Linux module).
public enum RadarDirectionMath {
    public static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        let rem = degrees.truncatingRemainder(dividingBy: 360.0)
        let positive = rem < 0 ? rem + 360.0 : rem
        if positive >= 360.0 || positive == 0.0 {
            return 0.0
        }
        return positive
    }
}

/// Transcribed from `ios/LinkUp/Signal/Radar6.swift` — only the members `FindCompass` reads.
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

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test file says `@testable import LinkUp`, exactly as it does in
// ios/LinkUpTests, so no test source is edited to run here.
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "LinkUp", path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $work"
echo "product sources are byte-identical copies; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done
echo "not copied (harness-only stubs): Sources/LinkUp/HarnessStubs.swift"

cd "$work"
# `FindDirectionUITruthTests` needs no repo path; DEBUG is on in the default (debug) configuration, which the
# Find-path-line test relies on.
FIND_UI_TAIL=${FIND_UI_TAIL:-40}
swift test 2>&1 | tail -n "$FIND_UI_TAIL"

# ---------------------------------------------------------------------------------------------------------------
# Parse-check the SwiftUI / UIKit / framework half. It cannot be compiled without Xcode (SwiftUI, UIKit,
# CoreLocation and NearbyInteraction do not exist on Linux), so the most this host can prove is that the files still
# parse — which is what catches a botched edit before CI does.
# ---------------------------------------------------------------------------------------------------------------
echo
echo "== swiftc -parse: the files this change touches that Linux cannot compile =="
for source in \
    "ios/LinkUp/Views/FindFriendView.swift" \
    "ios/LinkUp/Views/ShortestArcRotation.swift" \
    "ios/LinkUp/Views/CompassDialView.swift" \
    "ios/LinkUp/Views/RadarView.swift" \
    "ios/LinkUp/Radar/RadarUWBCoordinator.swift" \
    "ios/LinkUp/AppState.swift"
do
    if swiftc -parse "$repo_root/$source" 2>"$work/parse.err"; then
        echo "  parse OK   $source"
    else
        echo "  PARSE FAIL $source"
        cat "$work/parse.err"
        exit 1
    fi
done
