#!/usr/bin/env bash
# IOS-UWB-SPIKE (task 89220f17): run the spike's two pure XCTest files without Xcode.
#
# The token codec (`ios/LinkUp/Radar/UWBSpikeTokenCodec.swift`), the capability gate and the honesty
# declaration (`ios/LinkUp/Radar/UWBSpikeFinding.swift`) import Foundation and nothing else, so they
# compile outside the app. This script copies those two sources and the two test files into a throwaway
# SwiftPM package and runs `swift test`, which is how the 26 cases in `ios/LinkUpTests/UWBSpike*Tests.swift`
# were executed on a Linux box with no Apple toolchain (docs/ops/IOS-UWB-SPIKE.md §5).
#
# It is NOT a substitute for `xcodebuild build-for-testing` or a device build: it cannot see SwiftUI,
# UIKit or NearbyInteraction at all. It proves the codec and the gate, and nothing else.
#
# Usage:  tools/ios/uwb_spike_pure_tests.sh
# Needs:  a `swift` executable (Swift 5.9+). On Fedora: dnf download swift-lang swift-lang-runtime,
#         extract with rpm2cpio, then export PATH/LD_LIBRARY_PATH/LIBRARY_PATH to it.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/uwb-spike-pure-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run this in an Xcode environment" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"
cp "$repo_root/ios/LinkUp/Radar/UWBSpikeTokenCodec.swift" "$work/Sources/LinkUp/"
cp "$repo_root/ios/LinkUp/Radar/UWBSpikeFinding.swift" "$work/Sources/LinkUp/"
cp "$repo_root/ios/LinkUpTests/UWBSpikeCodecTests.swift" "$work/Tests/LinkUpTests/"
cp "$repo_root/ios/LinkUpTests/UWBSpikeGateTests.swift" "$work/Tests/LinkUpTests/"

cat > "$work/Package.swift" <<'MANIFEST'
// swift-tools-version:5.9
import PackageDescription

// The module is named LinkUp on purpose: the test files say `@testable import LinkUp`, exactly as they
// do in ios/LinkUpTests, so no test source is edited to run here.
let package = Package(
    name: "LinkUp",
    targets: [
        .target(name: "LinkUp", path: "Sources/LinkUp"),
        .testTarget(name: "LinkUpTests", dependencies: ["LinkUp"], path: "Tests/LinkUpTests"),
    ]
)
MANIFEST

echo "harness: $work"
echo "sources are byte-identical copies; verify with:"
for f in UWBSpikeTokenCodec.swift UWBSpikeFinding.swift; do
    echo "  sha256sum \"$repo_root/ios/LinkUp/Radar/$f\" \"$work/Sources/LinkUp/$f\""
done
cd "$work"
swift test 2>&1 | tail -n 40
