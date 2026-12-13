#!/usr/bin/env bash
# FIND-COMPASS-WRAP-UI (task cf58ecdf): run the shortest-arc tests with no Xcode and no simulator.
#
# `ios/LinkUp/Signal/ShortestArc.swift` imports Foundation and nothing else — it is pure arithmetic over Double —
# so it compiles outside the app, and the number it produces is the exact number the Find screen hands to
# `.rotationEffect`. That is what makes this provable on a Linux host: the bug being fixed is a NUMBER (359 -> 1
# must be +2, not -358), not a pixel.
#
# It is NOT a substitute for an Xcode run: it cannot see SwiftUI, so `ShortestArcRotation.swift` and the views
# that use it (`FindFriendView.swift`, `CompassDialView.swift`, `RadarView.swift`) are only `swiftc -parse`d —
# see the parse step at the end. Whether `+361°` renders where the identity says it does is the device half.
#
# Usage:  tools/ios/find_compass_shortest_arc_tests.sh
# Needs:  a `swift` executable on PATH (Swift 5.9+). On Fedora: dnf download swift-lang swift-lang-runtime,
#         rpm2cpio | cpio -id, then export PATH/LD_LIBRARY_PATH/LIBRARY_PATH to that root.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=${TMPDIR:-/tmp}/shortest-arc-$$
trap 'rm -rf "$work"' EXIT

if ! command -v swift >/dev/null 2>&1; then
    echo "FAIL no swift on PATH: install a Swift toolchain, or run ShortestArcTests from Xcode" >&2
    exit 2
fi

mkdir -p "$work/Sources/LinkUp" "$work/Tests/LinkUpTests"

# Byte-identical copies of product sources. Nothing here is edited to make it compile — there are no stubs,
# because the file under test imports Foundation only.
product_sources=(
    "ios/LinkUp/Signal/ShortestArc.swift"
)
for source in "${product_sources[@]}"; do
    cp "$repo_root/$source" "$work/Sources/LinkUp/"
done

test_sources=(
    "ios/LinkUpTests/ShortestArcTests.swift"
)
for source in "${test_sources[@]}"; do
    cp "$repo_root/$source" "$work/Tests/LinkUpTests/"
done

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
echo "product source is a byte-identical copy; verify with:"
for source in "${product_sources[@]}"; do
    echo "  sha256sum \"$repo_root/$source\" \"$work/Sources/LinkUp/$(basename "$source")\""
done

cd "$work"
swift test 2>&1 | tail -n 40

# ---------------------------------------------------------------------------------------------------------------
# Parse-check the SwiftUI half. It cannot be compiled without Xcode (SwiftUI/UIKit do not exist on Linux), so the
# most this host can prove is that the files still parse — which is what catches a botched edit before CI does.
# ---------------------------------------------------------------------------------------------------------------
echo
echo "== swiftc -parse: the SwiftUI files this change touches (no compilation on Linux) =="
for source in \
    "ios/LinkUp/Views/ShortestArcRotation.swift" \
    "ios/LinkUp/Views/FindFriendView.swift" \
    "ios/LinkUp/Views/CompassDialView.swift" \
    "ios/LinkUp/Views/RadarView.swift"
do
    if swiftc -parse "$repo_root/$source" 2>"$work/parse.err"; then
        echo "  parse OK   $source"
    else
        echo "  PARSE FAIL $source"
        cat "$work/parse.err"
        exit 1
    fi
done
