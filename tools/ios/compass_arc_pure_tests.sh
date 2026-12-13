#!/usr/bin/env bash
# FIND-COMPASS-WRAP-UI (task cf58ecdf): run the compass-angle tests without Xcode.
#
# The defect is pure arithmetic — a needle animated from a normalized `[0, 360)` angle takes the long way round when
# the heading crosses north — so the fix and its proof live in `ios/LinkUp/Signal/CompassArc.swift`, which imports
# Foundation and nothing else. `ios/LinkUp/Signal/FindCompass.swift` is compiled here too, so the integration claim
# ("the production model returns a normalized angle and the drawing unwraps it") is made against the product code.
#
# It is NOT a substitute for `xcodebuild build-for-testing`: SwiftUI is not visible here, so the two call sites in
# `ios/LinkUp/Views/FindFriendView.swift` (the pin arrow and the arrow + ±sigma wedge) are only `swiftc -parse`d,
# never rendered. Anything about what the screen actually draws on a phone is device-only.
#
# Usage:  tools/ios/compass_arc_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+). On Fedora: dnf download swift-lang swift-lang-runtime,
#         extract with rpm2cpio, then export PATH/LD_LIBRARY_PATH/LIBRARY_PATH to it.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/compass-arc-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run this in an Xcode environment" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Nothing in this list is edited to make it compile.
product_sources=(
    "ios/LinkUp/Signal/CompassArc.swift"
    "ios/LinkUp/Signal/FindCompass.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/CompassArcTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

# STUBS — the only file here that is not copied from the repo. `RadarDirectionMath` lives in
# `ios/LinkUp/Signal/RadarDirection.swift`, which imports CoreGraphics (no Swift module for it on Linux); `Radar6`
# lives in `Radar6.swift`, which pulls in LOC-FUSE, RADAR-3 and the indoor-fix model. Only the members
# `CompassArc` and `FindCompass` actually read are transcribed, literally identical, so a drift shows up as a
# failing angle here rather than as a silently passing assertion.
cat > "$work/Sources/LinkUp/HarnessStubs.swift" <<'STUBS'
// Harness-only transcriptions — NOT product source, and not copied from the repo.
import Foundation

// Transcribed from `ios/LinkUp/Signal/RadarDirection.swift:130` and `:141`.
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

    public static func shortestAngleDelta(from: Double, to: Double) -> Double {
        let a = normalizeDegrees(from)
        let b = normalizeDegrees(to)
        var delta = b - a
        if delta > 180.0 {
            delta -= 360.0
        } else if delta < -180.0 {
            delta += 360.0
        }
        return delta
    }
}

// Transcribed from `ios/LinkUp/Signal/Radar6.swift:130` and `:160` — only what `FindCompass` reads. `precision` is
// left out because nothing under test here reads it; a caller that did would fail to compile, not pass silently.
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
# `COMPASS_PURE_TAIL=120` when a failure scrolls past the default tail.
swift test 2>&1 | tail -n "${COMPASS_PURE_TAIL:-40}"
